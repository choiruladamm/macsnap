import AVFoundation
import AppKit
import Foundation
import Observation

/// View model managing post-recording auto-zoom export state, progress, cancellation, and file actions.
@Observable
final class RecordingPostStopModel {
    typealias ExportRunner = @Sendable (
        _ masterVideoURL: URL,
        _ eventLogURL: URL,
        _ config: RecordingExportConfig,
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
    private(set) var phase: RecordingPostStopPhase = .ready
    private(set) var thumbnail: NSImage?

    @ObservationIgnored private var isDetached = false
    @ObservationIgnored private var exportGeneration: UInt64 = 0
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var preparationTask: Task<Void, Never>?
    @ObservationIgnored private var thumbnailTask: Task<Void, Never>?
    @ObservationIgnored private let initialEventLog: RecordingEventLog?
    @ObservationIgnored private let configProvider: () -> RecordingExportConfig
    @ObservationIgnored private let exportRunner: ExportRunner
    @ObservationIgnored private let notify: (String, String) -> Void
    @ObservationIgnored private let shouldShowCompletionNotification: () -> Bool
    @ObservationIgnored private let onOpenEditor: (URL) -> Void
    @ObservationIgnored private let onDismiss: () -> Void
    @ObservationIgnored private var onDetachedFinish: (() -> Void)?

    init(
        masterVideoURL: URL,
        eventLog: RecordingEventLog?,
        defaultConfig: RecordingExportConfig? = nil,
        configProvider: @escaping () -> RecordingExportConfig = { AppPreferences.recordingExportConfig },
        exportRunner: @escaping ExportRunner = { masterURL, sidecarURL, config, allowWithoutEventLog, onProgress in
            try await RecordingExporter.export(
                masterVideoURL: masterURL,
                eventLogURL: sidecarURL,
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
        onDismiss: @escaping () -> Void
    ) {
        let initialConfig = defaultConfig ?? configProvider()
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
        self.onDismiss = onDismiss
    }

    var recordingTitle: String {
        masterVideoURL.deletingPathExtension().lastPathComponent
    }

    var formattedDuration: String {
        RecordingCoordinator.formatElapsedTime(seconds: Int(durationSeconds.rounded()))
    }

    var zoomSummaryText: String {
        // An export can hit an unreadable log after planning succeeded, so the error wins over the count.
        if phase.isEventLogError {
            return "Cursor & zoom data unreadable"
        }
        guard let detectedSegmentCount else {
            return "Analyzing zoom…"
        }
        if detectedSegmentCount == 1 {
            return "1 zoom moment"
        } else if detectedSegmentCount > 1 {
            return "\(detectedSegmentCount) zoom moments"
        } else if eventLogWarning != nil {
            return "No cursor or zoom data"
        } else {
            return "Cursor redraw only"
        }
    }

    /// One line under the title: "0:25 · 2 zoom moments · Follow".
    var metaText: String {
        var parts = [formattedDuration, zoomSummaryText]
        if detectedSegmentCount.map({ $0 > 0 }) ?? false, !phase.isEventLogError {
            parts.append(zoomStyle == .follow ? "Follow" : "Clicks")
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

    /// Settings → Recording defaults, with the zoom style chosen in the card applied.
    private var effectiveConfig: RecordingExportConfig {
        var config = configProvider()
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
        let plannerConfig = effectiveConfig.plannerConfig

        preparationTask = Task { @concurrent [weak self] in
            let analysis = Self.analyzeEventLog(
                preloadedLog: preloadedLog,
                sidecarURL: sidecarURL,
                plannerConfig: plannerConfig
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
        guard !phase.isExporting else { return }

        exportGeneration &+= 1
        let generation = exportGeneration

        var config = effectiveConfig
        config.codec = codec
        config.resolution = resolution
        config.frameStyle = frameStyleEnabled ? .framedDefault : .none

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
                let result = try await runner(
                    masterURL,
                    sidecarURL,
                    config,
                    allowWithoutEventLog,
                    reportProgress
                )
                await MainActor.run {
                    guard let self, self.exportGeneration == generation else { return }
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
                    self.phase = .ready
                    self.exportTask = nil
                    self.finishDetachedLifecycleIfNeeded()
                }
            } catch RecordingExportError.cancelled {
                await MainActor.run {
                    guard let self, self.exportGeneration == generation else { return }
                    self.phase = .ready
                    self.exportTask = nil
                    self.finishDetachedLifecycleIfNeeded()
                }
            } catch let error as RecordingExportError where error.isEventLogError {
                await MainActor.run {
                    guard let self, self.exportGeneration == generation else { return }
                    let message = error.localizedDescription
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
        if phase.isExporting {
            phase = .ready
        }
        finishDetachedLifecycleIfNeeded()
    }

    /// Detaches an in-flight export so another post-stop panel can appear without killing this export.
    func detachForBackgroundCompletion(onFinished: @escaping () -> Void) {
        isDetached = true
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
        cancelExport()
        cancelNonExportTasks()
        onDismiss()
    }

    func openInEditor() {
        let targetURL = masterVideoURL
        cancelExport()
        cancelNonExportTasks()
        onDismiss()
        onOpenEditor(targetURL)
    }

    func dismiss() {
        cancelExport()
        cancelNonExportTasks()
        onDismiss()
    }

    func revealOriginal() {
        NSWorkspace.shared.activateFileViewerSelecting([masterVideoURL])
    }

    func copyOriginal() {
        Clipboard.copyCaptures(at: [masterVideoURL])
    }

    func copyExported() {
        guard case let .completed(result) = phase else { return }
        Clipboard.copyCaptures(at: [result.outputURL])
    }

    /// Moves the recording and its sidecars to the Trash and closes the card.
    func moveOriginalToTrash() {
        cancelExport()
        cancelNonExportTasks()
        let fileManager = FileManager.default
        var trashed: [URL] = []
        for url in [masterVideoURL] + RecordingFileNaming.allSidecarURLs(for: masterVideoURL)
        where fileManager.fileExists(atPath: url.path(percentEncoded: false)) {
            do {
                try fileManager.trashItem(at: url, resultingItemURL: nil)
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
        onDismiss()
    }

    func revealExported() {
        guard case let .completed(result) = phase else { return }
        NSWorkspace.shared.activateFileViewerSelecting([result.outputURL])
    }

    func openExported() {
        guard case let .completed(result) = phase else { return }
        NSWorkspace.shared.open(result.outputURL)
    }

    private func finishDetachedLifecycleIfNeeded() {
        guard isDetached, let callback = onDetachedFinish else { return }
        onDetachedFinish = nil
        callback()
    }

    private nonisolated static func analyzeEventLog(
        preloadedLog: RecordingEventLog?,
        sidecarURL: URL,
        plannerConfig: ZoomPlannerConfig
    ) -> EventLogAnalysis {
        if let preloadedLog {
            let count = ZoomPlanner.plan(log: preloadedLog, config: plannerConfig).count
            return .planned(duration: preloadedLog.video.duration, segmentCount: count, aspectRatio: aspectRatio(of: preloadedLog))
        }
        do {
            switch try RecordingExporter.loadEventLog(at: sidecarURL) {
            case let .loaded(log):
                let count = ZoomPlanner.plan(log: log, config: plannerConfig).count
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
