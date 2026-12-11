import AVFoundation
import AppKit
import Foundation
import Observation
import OSLog

/// View model managing post-recording auto-zoom export state, progress, cancellation, and file actions.
@Observable
final class RecordingPostStopModel {
    typealias ExportRunner = @Sendable (
        _ masterVideoURL: URL,
        _ eventLogURL: URL,
        _ config: RecordingExportConfig,
        _ edits: RecordingPostStopEdits?,
        _ allowExportWithoutEventLog: Bool,
        _ onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> RecordingExportResult

    private nonisolated enum EventLogAnalysis: Sendable {
        case planned(duration: Double, segmentCount: Int, aspectRatio: Double?)
        case missing
        case unreadable(String)
    }

    let id = UUID()
    let masterVideoURL: URL
    let eventLogURL: URL
    /// Display the recording came from, so the card appears on that screen.
    let sourceDisplayID: UInt32?
    private(set) var durationSeconds: Double
    private(set) var detectedSegmentCount: Int?
    private(set) var eventLogWarning: String?
    /// Width ÷ height of the recording, for the card preview. Clamped so odd sizes stay readable.
    private(set) var videoAspectRatio: Double

    var codec: RecordingExportCodec
    var resolution: RecordingExportResolution
    var frameStyleEnabled: Bool
    var zoomStyle: ZoomStyle {
        didSet {
            guard zoomStyle != oldValue else { return }
            replanForZoomStyle()
        }
    }
    var isShowingExportOptions = false
    private(set) var pendingAction: RecordingPostStopPendingAction?
    private(set) var phase: RecordingPostStopPhase = .ready
    private(set) var thumbnail: NSImage?

    /// Set once the card starts closing (fade, editor handoff, background, trash). Every card action is
    /// a no-op from then on, so a click or Return on the fading card can't start work nobody tracks.
    @ObservationIgnored private(set) var isClosing = false
    @ObservationIgnored private var isDetached = false
    @ObservationIgnored private var exportGeneration: UInt64 = 0
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var preparationTask: Task<Void, Never>?
    @ObservationIgnored private var thumbnailTask: Task<Void, Never>?
    @ObservationIgnored private let initialEventLog: RecordingEventLog?
    /// The recording's saved editor edits (`.macsnap-edit.json`), read once when the card is created.
    /// The card only reads it: options changed here apply to one export and never rewrite the file.
    @ObservationIgnored private let editProject: RecordingEditProject?
    /// Zoom style the saved edits were made with. Picking another style in the card replans zoom for this export.
    @ObservationIgnored private let editedZoomStyle: ZoomStyle?
    @ObservationIgnored private let configProvider: () -> RecordingExportConfig
    @ObservationIgnored private let exportRunner: ExportRunner
    @ObservationIgnored private let notify: (String, String) -> Void
    @ObservationIgnored private let shouldShowCompletionNotification: () -> Bool
    @ObservationIgnored private let onOpenEditor: (URL) -> Void
    @ObservationIgnored private let onDetachToBackground: () -> Void
    @ObservationIgnored private let trashItem: (URL) throws -> Void
    @ObservationIgnored private let onDismiss: () -> Void
    @ObservationIgnored private var onDetachedFinish: (() -> Void)?

    init(
        masterVideoURL: URL,
        eventLog: RecordingEventLog?,
        defaultConfig: RecordingExportConfig? = nil,
        configProvider: @escaping () -> RecordingExportConfig = { AppPreferences.recordingExportConfig },
        exportRunner: @escaping ExportRunner = { masterURL, sidecarURL, config, edits, allowWithoutEventLog, onProgress in
            try await RecordingExporter.export(
                masterVideoURL: masterURL,
                eventLogURL: sidecarURL,
                overrideSegments: edits?.segments,
                trimRange: edits?.trimRange,
                config: config,
                allowExportWithoutEventLog: allowWithoutEventLog,
                onProgress: onProgress
            )
        },
        notify: @escaping (String, String) -> Void = { title, body in
            Notifier.post(title, body: body)
        },
        shouldShowCompletionNotification: @escaping () -> Bool = { AppPreferences.showCaptureNotification },
        onOpenEditor: @escaping (URL) -> Void = { RecordingEditorCoordinator.shared.open(masterVideoURL: $0) },
        onDetachToBackground: @escaping () -> Void = {},
        trashItem: @escaping (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) },
        onDismiss: @escaping () -> Void
    ) {
        let editProject = Self.loadEditProject(for: masterVideoURL)
        let initialConfig = Self.baseConfig(defaults: defaultConfig ?? configProvider(), editProject: editProject)
        self.editProject = editProject
        self.editedZoomStyle = editProject.map { _ in initialConfig.plannerConfig.style }
        self.masterVideoURL = masterVideoURL
        self.eventLogURL = RecordingFileNaming.eventsSidecarURL(for: masterVideoURL)
        self.initialEventLog = eventLog
        self.sourceDisplayID = eventLog?.source.displayID
        self.durationSeconds = eventLog?.video.duration ?? 0.0
        self.videoAspectRatio = Self.clampedAspectRatio(eventLog.map { Double($0.video.width) / Double(max(1, $0.video.height)) })
        self.zoomStyle = initialConfig.plannerConfig.style
        self.codec = initialConfig.codec
        self.resolution = initialConfig.resolution
        self.frameStyleEnabled = initialConfig.frameStyle.isEnabled
        self.configProvider = defaultConfig.map { fixed in { fixed } } ?? configProvider
        self.exportRunner = exportRunner
        self.notify = notify
        self.shouldShowCompletionNotification = shouldShowCompletionNotification
        self.onOpenEditor = onOpenEditor
        self.onDetachToBackground = onDetachToBackground
        self.trashItem = trashItem
        self.onDismiss = onDismiss
    }

    /// True only when Esc should invoke the card's own cancel/close shortcut rather than a popover or confirmation.
    var allowsCardCancelShortcut: Bool {
        !isShowingExportOptions && pendingAction == nil
    }

    var recordingTitle: String {
        Self.displayTitle(for: masterVideoURL)
    }

    /// Formats auto-generated MacSnap recording filenames as a readable date and time so the card
    /// never middle-truncates the timestamp; custom filenames pass through unchanged.
    nonisolated static func displayTitle(
        for videoURL: URL,
        locale: Locale = .current,
        calendar: Calendar = .current
    ) -> String {
        let stem = videoURL.deletingPathExtension().lastPathComponent
        guard let parsed = RecordingFileNaming.autoGeneratedTimestamp(from: stem, calendar: calendar) else {
            return stem
        }
        let formattedDate = parsed.date.formatted(
            Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
                .month(.abbreviated)
                .day()
                .hour()
                .minute()
        )
        if let collisionIndex = parsed.collisionIndex {
            return "Recording · \(formattedDate) (\(collisionIndex))"
        }
        return "Recording · \(formattedDate)"
    }

    /// True when the recording has saved editor edits that this card exports with.
    var hasSavedEdits: Bool {
        editProject != nil
    }

    var formattedDuration: String {
        // A saved trim shortens what gets exported, so the card shows the trimmed length.
        let seconds = if let trim = exportEdits?.trimRange {
            durationSeconds > 0 ? trim.clamped(to: durationSeconds).duration : trim.duration
        } else {
            durationSeconds
        }
        return RecordingCoordinator.formatElapsedTime(seconds: Int(seconds.rounded()))
    }

    var zoomSummaryText: String {
        // An export can hit an unreadable log after planning succeeded, so the error wins over the count.
        if phase.isEventLogError {
            return "Zoom data unreadable"
        }
        guard let detectedSegmentCount else {
            return "Analyzing zoom…"
        }
        if detectedSegmentCount == 1 {
            return "1 zoom"
        } else if detectedSegmentCount > 1 {
            return "\(detectedSegmentCount) zooms"
        } else if eventLogWarning != nil {
            return "No zoom data"
        } else {
            return "Cursor only"
        }
    }

    /// One line under the title: "0:29 · 2 zooms · Follow cursor".
    var metaText: String {
        var parts = [formattedDuration, zoomSummaryText]
        if detectedSegmentCount.map({ $0 > 0 }) ?? false, !phase.isEventLogError {
            parts.append(zoomStyle.title)
        }
        return parts.joined(separator: " · ")
    }

    /// Current export choice, shown next to the export options button: "MP4 · H.264 · Source".
    var exportSummaryText: String {
        var parts = ["MP4", codec.title, resolution.title]
        if frameStyleEnabled {
            parts.append("Framed")
        }
        return parts.joined(separator: " · ")
    }

    /// Footnote in the export options popover: where the starting values come from.
    var exportOptionsFootnote: String {
        guard hasSavedEdits else { return "Defaults come from Settings → Recording." }
        if editedZoomStyle != nil, zoomStyle != editedZoomStyle {
            return "Zoom is replanned for this style; your edited zooms aren’t used.\nChanges here apply to this export only."
        }
        return "Starts from this recording’s edits.\nChanges here apply to this export only."
    }

    /// Zoom segments and trim from the saved edits, or `nil` to plan zoom from the event log.
    /// The edited segments only apply while the card keeps the zoom style they were made with.
    private var exportEdits: RecordingPostStopEdits? {
        guard let editProject else { return nil }
        return RecordingPostStopEdits(
            segments: zoomStyle == editedZoomStyle ? editProject.segments : nil,
            trimRange: editProject.trimRange.endTime > 0 ? editProject.trimRange : nil
        )
    }

    /// The saved edits when present (mapped exactly as the editor exports them), else Settings → Recording defaults.
    private nonisolated static func baseConfig(
        defaults: RecordingExportConfig,
        editProject: RecordingEditProject?
    ) -> RecordingExportConfig {
        guard let editProject else { return defaults }
        return editProject.exportConfig(plannerConfig: editProject.plannerConfig(base: defaults.plannerConfig))
    }

    private static let logger = Logger(subsystem: "com.choiruladamm.macsnap", category: "recording")

    /// Reads `.macsnap-edit.json` next to the master. A missing file is the common case; an unreadable
    /// one is logged and ignored so the card falls back to Settings defaults without touching the file.
    private static func loadEditProject(for masterVideoURL: URL) -> RecordingEditProject? {
        let url = RecordingFileNaming.editProjectSidecarURL(for: masterVideoURL)
        switch RecordingEditProject.loadSidecar(at: url) {
        case let .loaded(project):
            return project
        case .missing:
            return nil
        case let .unreadable(message):
            logger.error("Post-stop export ignores unreadable edit file \(url.lastPathComponent, privacy: .public): \(message, privacy: .public)")
            return nil
        }
    }

    /// Saved edits (or Settings → Recording defaults), with the zoom style chosen in the card applied.
    private var effectiveConfig: RecordingExportConfig {
        var config = Self.baseConfig(defaults: configProvider(), editProject: editProject)
        let base = config.plannerConfig
        if base.style != zoomStyle {
            config.plannerConfig = .forSensitivity(
                base.style == .clicks ? base.sensitivity : AppPreferences.recordingZoomSensitivity,
                zoomLevel: base.zoomLevel,
                style: zoomStyle
            )
        }
        return config
    }

    private func replanForZoomStyle() {
        preparationTask?.cancel()
        preparationTask = nil
        detectedSegmentCount = nil
        prepareMetadata()
    }

    /// Decodes `.events.json` (if not already loaded) and runs `ZoomPlanner` off the main actor.
    func prepareMetadata() {
        guard preparationTask == nil else { return }
        let preloadedLog = initialEventLog
        let sidecarURL = eventLogURL
        let config = effectiveConfig
        let plannerConfig = config.plannerConfig
        let editedSegmentCount = exportEdits?.segments.map { config.autoZoomEnabled ? $0.count : 0 }

        preparationTask = Task { @concurrent [weak self] in
            let analysis = Self.analyzeEventLog(
                preloadedLog: preloadedLog,
                sidecarURL: sidecarURL,
                plannerConfig: plannerConfig,
                editedSegmentCount: editedSegmentCount
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                switch analysis {
                case let .planned(duration, segmentCount, aspectRatio):
                    if self.durationSeconds <= 0 {
                        self.durationSeconds = duration
                    }
                    if let aspectRatio {
                        self.videoAspectRatio = Self.clampedAspectRatio(aspectRatio)
                    }
                    self.detectedSegmentCount = segmentCount
                    self.eventLogWarning = nil
                case .missing:
                    self.detectedSegmentCount = 0
                    self.eventLogWarning = "Cursor and zoom data wasn’t found — export will omit cursor and auto-zoom."
                case let .unreadable(message):
                    self.detectedSegmentCount = 0
                    self.eventLogWarning = nil
                    if case .ready = self.phase {
                        self.phase = .eventLogError(message)
                    }
                }
            }
        }
    }

    /// Awaits any active metadata preparation task (primarily for deterministic unit testing).
    func waitForPreparation() async {
        await preparationTask?.value
    }

    func loadThumbnail() {
        guard thumbnailTask == nil, thumbnail == nil else { return }
        let url = masterVideoURL
        thumbnailTask = Task { @concurrent [weak self] in
            async let assetDuration = Self.loadDuration(url: url)
            let cgImage = await Self.generateFirstFrame(url: url)
            let duration = await assetDuration
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                if let cgImage {
                    self.thumbnail = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                }
                // Without an events sidecar the file itself is the only source of the duration.
                if self.durationSeconds <= 0, let duration {
                    self.durationSeconds = duration
                }
            }
        }
    }

    func startExport(allowWithoutEventLog: Bool = false) {
        guard !isClosing, !phase.isExporting else { return }

        isShowingExportOptions = false
        pendingAction = nil
        exportGeneration &+= 1
        let generation = exportGeneration

        var config = effectiveConfig
        config.codec = codec
        config.resolution = resolution
        // Turning the frame on keeps the recording's own frame style, even if it was switched off in the editor.
        // With no saved style this is `.framedDefault` (`.none` only differs by `isEnabled`).
        var frame = editProject?.frameStyle ?? .none
        frame.isEnabled = true
        config.frameStyle = frameStyleEnabled ? frame : .none
        let edits = exportEdits

        let masterURL = masterVideoURL
        let sidecarURL = eventLogURL
        let runner = exportRunner
        let reportProgress: @Sendable (Double) -> Void = { [weak self] progress in
            Task { @MainActor in
                guard let self, self.exportGeneration == generation, self.phase.isExporting else { return }
                self.phase = .exporting(progress: progress)
            }
        }
        phase = .exporting(progress: 0.0)

        exportTask?.cancel()
        exportTask = Task { @concurrent [weak self] in
            do {
                // Clamp edits to the master's real length, as the editor does when it opens the recording.
                let clampedEdits = await Self.clamped(edits, masterURL: masterURL)
                let result = try await runner(
                    masterURL,
                    sidecarURL,
                    config,
                    clampedEdits,
                    allowWithoutEventLog,
                    reportProgress
                )
                await MainActor.run {
                    guard let self, self.exportGeneration == generation else { return }
                    self.pendingAction = nil
                    self.phase = .completed(result)
                    self.exportTask = nil
                    NotificationCenter.default.post(
                        name: RecordingCoordinator.didFinishRecordingNotification,
                        object: result.outputURL
                    )
                    if self.isDetached || self.shouldShowCompletionNotification() {
                        self.notify(
                            "Auto-zoom export ready",
                            result.outputURL.lastPathComponent
                        )
                    }
                    self.finishDetachedLifecycleIfNeeded()
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard let self, self.exportGeneration == generation else { return }
                    self.pendingAction = nil
                    self.phase = .ready
                    self.exportTask = nil
                    self.finishDetachedLifecycleIfNeeded()
                }
            } catch RecordingExportError.cancelled {
                await MainActor.run {
                    guard let self, self.exportGeneration == generation else { return }
                    self.pendingAction = nil
                    self.phase = .ready
                    self.exportTask = nil
                    self.finishDetachedLifecycleIfNeeded()
                }
            } catch let error as RecordingExportError where error.isEventLogError {
                await MainActor.run {
                    guard let self, self.exportGeneration == generation else { return }
                    let message = error.localizedDescription
                    self.pendingAction = nil
                    self.phase = .eventLogError(message)
                    self.exportTask = nil
                    if self.isDetached {
                        self.notify("Auto-zoom export failed", message)
                    }
                    self.finishDetachedLifecycleIfNeeded()
                }
            } catch {
                await MainActor.run {
                    guard let self, self.exportGeneration == generation else { return }
                    let message = error.localizedDescription
                    self.pendingAction = nil
                    self.phase = .failed(message)
                    self.exportTask = nil
                    if self.isDetached {
                        self.notify("Auto-zoom export failed", message)
                    }
                    self.finishDetachedLifecycleIfNeeded()
                }
            }
        }
    }

    func cancelExport() {
        exportGeneration &+= 1
        exportTask?.cancel()
        exportTask = nil
        pendingAction = nil
        if phase.isExporting {
            phase = .ready
        }
        finishDetachedLifecycleIfNeeded()
    }

    /// Routes an Escape key press so popovers and confirmations close before the card.
    /// Returns `true` when Escape was handled.
    @discardableResult
    func handleEscape() -> Bool {
        guard !isClosing else { return true }
        if isShowingExportOptions {
            isShowingExportOptions = false
            return true
        }
        if pendingAction != nil {
            pendingAction = nil
            return true
        }
        if phase.isExporting {
            pendingAction = .dismiss
            return true
        }
        dismissImmediately()
        return true
    }

    func requestCancelExport() {
        guard !isClosing, phase.isExporting else { return }
        isShowingExportOptions = false
        pendingAction = .cancelExport
    }

    func cancelPendingAction() {
        guard !isClosing else { return }
        pendingAction = nil
    }

    func continueExportInBackground() {
        guard !isClosing else { return }
        guard phase.isExporting else {
            pendingAction = nil
            dismissImmediately()
            return
        }
        isShowingExportOptions = false
        pendingAction = nil
        isClosing = true
        onDetachToBackground()
    }

    func confirmPendingAction() {
        guard !isClosing, let action = pendingAction else { return }
        pendingAction = nil
        switch action {
        case .dismiss:
            cancelExport()
            dismissImmediately()
        case .cancelExport:
            cancelExport()
        case .keepOriginal:
            cancelExport()
            dismissImmediately()
        case .openInEditor:
            cancelExport()
            openEditorImmediately()
        case .moveToTrash:
            cancelExport()
            moveOriginalToTrashImmediately()
        }
    }

    /// Detaches an in-flight export so another post-stop panel can appear without killing this export.
    func detachForBackgroundCompletion(onFinished: @escaping () -> Void) {
        isDetached = true
        pendingAction = nil
        isShowingExportOptions = false
        cancelNonExportTasks()
        if phase.isExporting {
            onDetachedFinish = onFinished
        } else {
            onFinished()
        }
    }

    func cancelNonExportTasks() {
        thumbnailTask?.cancel()
        thumbnailTask = nil
        preparationTask?.cancel()
        preparationTask = nil
    }

    func keepOriginal() {
        guard !isClosing else { return }
        if phase.isExporting {
            isShowingExportOptions = false
            pendingAction = .keepOriginal
            return
        }
        dismissImmediately()
    }

    func openInEditor() {
        guard !isClosing else { return }
        if phase.isExporting {
            isShowingExportOptions = false
            pendingAction = .openInEditor
            return
        }
        openEditorImmediately()
    }

    func dismiss() {
        guard !isClosing else { return }
        if phase.isExporting {
            isShowingExportOptions = false
            pendingAction = .dismiss
            return
        }
        dismissImmediately()
    }

    func revealOriginal() {
        guard !isClosing else { return }
        NSWorkspace.shared.activateFileViewerSelecting([masterVideoURL])
    }

    func copyOriginal() {
        guard !isClosing else { return }
        Clipboard.copyCaptures(at: [masterVideoURL])
    }

    func copyExported() {
        guard !isClosing, case let .completed(result) = phase else { return }
        Clipboard.copyCaptures(at: [result.outputURL])
    }

    /// Moves the recording and its sidecars to the Trash and closes the card.
    func moveOriginalToTrash() {
        guard !isClosing else { return }
        if phase.isExporting {
            isShowingExportOptions = false
            pendingAction = .moveToTrash
            return
        }
        moveOriginalToTrashImmediately()
    }

    func revealExported() {
        guard !isClosing, case let .completed(result) = phase else { return }
        NSWorkspace.shared.activateFileViewerSelecting([result.outputURL])
    }

    func openExported() {
        guard !isClosing, case let .completed(result) = phase else { return }
        NSWorkspace.shared.open(result.outputURL)
    }

    /// Populates static display state for offscreen screenshot and layout verification tests.
    func configureForPreview(
        phase: RecordingPostStopPhase,
        durationSeconds: Double = 29,
        detectedSegmentCount: Int? = 1,
        eventLogWarning: String? = nil,
        pendingAction: RecordingPostStopPendingAction? = nil,
        thumbnail: NSImage? = nil
    ) {
        self.phase = phase
        self.durationSeconds = durationSeconds
        self.detectedSegmentCount = detectedSegmentCount
        self.eventLogWarning = eventLogWarning
        self.pendingAction = pendingAction
        self.thumbnail = thumbnail
    }

    private func dismissImmediately() {
        isClosing = true
        isShowingExportOptions = false
        pendingAction = nil
        cancelNonExportTasks()
        onDismiss()
    }

    private func openEditorImmediately() {
        let targetURL = masterVideoURL
        isClosing = true
        isShowingExportOptions = false
        pendingAction = nil
        cancelNonExportTasks()
        // Editor first: the card closes once the editor window is up, never leaving an empty gap.
        onOpenEditor(targetURL)
        onDismiss()
    }

    private func moveOriginalToTrashImmediately() {
        isShowingExportOptions = false
        pendingAction = nil
        cancelNonExportTasks()
        let fileManager = FileManager.default
        var trashed: [URL] = []
        for url in [masterVideoURL] + RecordingFileNaming.allSidecarURLs(for: masterVideoURL)
        where fileManager.fileExists(atPath: url.path(percentEncoded: false)) {
            do {
                try trashItem(url)
                trashed.append(url)
            } catch {
                notify("Couldn’t move recording to Trash", error.localizedDescription)
                return
            }
        }
        NotificationCenter.default.post(
            name: LibraryFileOperations.didTrashCapturesNotification,
            object: nil,
            userInfo: [LibraryFileOperations.trashedURLsUserInfoKey: trashed]
        )
        isClosing = true
        onDismiss()
    }

    private func finishDetachedLifecycleIfNeeded() {
        guard isDetached, let callback = onDetachedFinish else { return }
        onDetachedFinish = nil
        callback()
    }

    private nonisolated static func analyzeEventLog(
        preloadedLog: RecordingEventLog?,
        sidecarURL: URL,
        plannerConfig: ZoomPlannerConfig,
        editedSegmentCount: Int?
    ) -> EventLogAnalysis {
        if let preloadedLog {
            let count = editedSegmentCount ?? ZoomPlanner.plan(log: preloadedLog, config: plannerConfig).count
            return .planned(duration: preloadedLog.video.duration, segmentCount: count, aspectRatio: aspectRatio(of: preloadedLog))
        }
        do {
            switch try RecordingExporter.loadEventLog(at: sidecarURL) {
            case let .loaded(log):
                let count = editedSegmentCount ?? ZoomPlanner.plan(log: log, config: plannerConfig).count
                return .planned(duration: log.video.duration, segmentCount: count, aspectRatio: aspectRatio(of: log))
            case .missing:
                return .missing
            }
        } catch {
            return .unreadable(error.localizedDescription)
        }
    }

    private nonisolated static func aspectRatio(of log: RecordingEventLog) -> Double? {
        guard log.video.width > 0, log.video.height > 0 else { return nil }
        return Double(log.video.width) / Double(log.video.height)
    }

    private nonisolated static func clampedAspectRatio(_ ratio: Double?) -> Double {
        guard let ratio, ratio.isFinite, ratio > 0 else { return 16.0 / 9.0 }
        return min(max(ratio, 4.0 / 3.0), 21.0 / 9.0)
    }

    @concurrent
    private static func clamped(_ edits: RecordingPostStopEdits?, masterURL: URL) async -> RecordingPostStopEdits? {
        guard let edits, let duration = await loadDuration(url: masterURL) else { return edits }
        return RecordingPostStopEdits(
            segments: edits.segments.map { RecordingTimelineEditor.sanitizedSegments($0, totalDuration: duration) },
            trimRange: edits.trimRange?.clamped(to: duration)
        )
    }

    @concurrent
    private static func loadDuration(url: URL) async -> Double? {
        guard let duration = try? await AVURLAsset(url: url).load(.duration),
              duration.isValid, duration.seconds.isFinite, duration.seconds > 0 else { return nil }
        return duration.seconds
    }

    @concurrent
    private static func generateFirstFrame(url: URL) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 720, height: 480)
        return try? await generator.image(at: .zero).image
    }
}
