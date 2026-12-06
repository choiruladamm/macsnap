import AVFoundation
import AppKit
import CoreGraphics
import CoreMedia
import Foundation
import Observation

/// Main-actor view model driving the F8c Recording Editor: live `AVPlayer` composition preview,
/// timeline segment & trim editing, synchronous `UndoManager` history, project-file persistence,
/// off-main thumbnail/waveform loading, and MP4/GIF export.
@Observable
final class RecordingEditorModel {
    static let autoDetectTitle = "Auto-Detect"
    static let autoDetectSymbolName = "viewfinder"
    static let autoDetectHelpText = "Auto-detect zoom segments from recorded activity while keeping ones you added or edited"
    static let autoDetectUndoActionName = "Auto-Detect Zoom Segments"

    private static let autoSaveDebounceDuration: Duration = .milliseconds(350)
    private static let shuttleRates: [Float] = [1.0, 2.0, 4.0]

    private(set) var masterVideoURL: URL
    private(set) var eventLogURL: URL
    private(set) var projectFileURL: URL

    let player = AVPlayer()

    private(set) var eventLog: RecordingEventLog?
    private(set) var eventLogErrorMessage: String?
    private(set) var isEventLogMissing = false
    private(set) var projectFileErrorMessage: String?
    private(set) var isSavingDisabled = false
    private(set) var wasMasterTrashed = false
    private(set) var totalDuration = 0.0
    private(set) var sourceSize = CGSize(width: 1920, height: 1080)
    private(set) var frameRate = 60.0
    private(set) var hasAudioTrack = false
    private(set) var isLoaded = false
    private(set) var loadErrorMessage: String?
    private(set) var saveErrorMessage: String?
    var isSaveErrorPresented = false

    private(set) var project: RecordingEditProject
    var selectedSegmentID: UUID? {
        didSet {
            if selectedSegmentID != nil { isTrimSelected = false }
        }
    }
    /// True while a trim handle is the inspector's selection (cleared by selecting a segment).
    private(set) var isTrimSelected = false

    private(set) var currentTime = 0.0
    private(set) var isPlaying = false
    private(set) var playbackRate: Float = 0.0

    private(set) var thumbnails: [CGImage] = []
    private(set) var waveformSamples: [Float] = []
    private(set) var isLoadingMedia = false

    private(set) var renderPlan: RecordingRenderPlan?
    private(set) var canUndo = false
    private(set) var canRedo = false
    private(set) var hasUnsavedChanges = false

    var exportFormat: RecordingExportFormat = .mp4
    var isExportSheetPresented = false
    private(set) var exportPhase: RecordingEditorExportPhase = .idle

    @ObservationIgnored private let defaultConfig: RecordingExportConfig
    @ObservationIgnored private var videoTrackID: CMPersistentTrackID?
    @ObservationIgnored private var assetDuration: CMTime = .zero
    @ObservationIgnored private var timeObserverToken: Any?
    @ObservationIgnored private var endObserverTask: Task<Void, Never>?
    @ObservationIgnored private var mediaTask: Task<Void, Never>?
    @ObservationIgnored private var autoSaveTask: Task<Void, Never>?
    @ObservationIgnored private var seekRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var exportGeneration: UInt64 = 0
    @ObservationIgnored private var interactiveStartProject: RecordingEditProject?
    @ObservationIgnored private var interactiveStartSelection: UUID?
    @ObservationIgnored private var isApplyingUndoRedo = false
    @ObservationIgnored private var isTornDown = false
    @ObservationIgnored private var persistsToDisk: Bool
    @ObservationIgnored private weak var observedUndoManager: UndoManager?
    @ObservationIgnored private var undoObserverTokens: [any NSObjectProtocol] = []
    @ObservationIgnored private var libraryObserverTokens: [any NSObjectProtocol] = []
    @ObservationIgnored private let onExportCompleted: ((RecordingExportResult, RecordingExportFormat) -> Void)?
    @ObservationIgnored private let onRequestClose: (() -> Void)?

    init(
        masterVideoURL: URL,
        defaultConfig: RecordingExportConfig = .default,
        persistsToDisk: Bool = true,
        onRequestClose: (() -> Void)? = nil,
        onExportCompleted: ((RecordingExportResult, RecordingExportFormat) -> Void)? = nil
    ) {
        self.masterVideoURL = masterVideoURL
        self.eventLogURL = RecordingFileNaming.eventsSidecarURL(for: masterVideoURL)
        self.projectFileURL = RecordingFileNaming.editProjectSidecarURL(for: masterVideoURL)
        self.defaultConfig = defaultConfig
        self.persistsToDisk = persistsToDisk
        self.onRequestClose = onRequestClose
        self.onExportCompleted = onExportCompleted
        self.project = RecordingEditProject.initial(
            duration: 0.0,
            eventLog: nil,
            defaultConfig: defaultConfig
        )
        player.actionAtItemEnd = .pause
        startObservingLibraryChanges()
    }

    var recordingTitle: String {
        let stem = masterVideoURL.deletingPathExtension().lastPathComponent
        return LibraryCaptureTitleFormatter.recordingTitle(forStem: stem) ?? stem
    }

    var selectedSegment: ZoomSegment? {
        guard let selectedSegmentID else { return nil }
        return project.segments.first { $0.id == selectedSegmentID }
    }

    var activeSegmentAtPlayhead: ZoomSegment? {
        RecordingTimelineEditor.activeSegment(at: currentTime, in: project)
    }

    var isTrimmed: Bool {
        project.trimRange.isTrimmed(totalDuration: totalDuration)
    }

    var trimmedDuration: Double {
        project.trimRange.duration
    }

    var isPlayheadOutsideTrim: Bool {
        isTrimmed && !project.trimRange.contains(currentTime, tolerance: 0.02)
    }

    var previewOutputSize: CGSize {
        renderPlan?.outputSize ?? project.exportConfig().resolvedOutputSize(for: sourceSize)
    }

    var currentCameraRect: CameraRect {
        guard project.autoZoomEnabled, let renderPlan else {
            return .fullFrame
        }
        return renderPlan.cameraTimeline.cameraRect(at: currentTime)
    }

    var mp4OutputSize: CGSize {
        project.exportResolution.outputSize(for: sourceSize)
    }

    var gifOutputSize: CGSize {
        project.gifConfig.resolvedOutputSize(for: sourceSize)
    }

    var activeExportOutputSize: CGSize {
        switch exportFormat {
        case .mp4:
            mp4OutputSize
        case .gif:
            gifOutputSize
        }
    }

    var estimatedExportBytes: Int64 {
        switch exportFormat {
        case .mp4:
            RecordingExportSizeEstimator.estimatedMP4Bytes(
                codec: project.exportCodec,
                outputSize: mp4OutputSize,
                frameRate: frameRate,
                duration: trimmedDuration,
                hasAudioTrack: hasAudioTrack
            )
        case .gif:
            RecordingExportSizeEstimator.estimatedGIFBytes(
                config: project.gifConfig,
                sourceSize: sourceSize,
                duration: trimmedDuration
            )
        }
    }

    /// Predicts the collision-free output URL next to the master recording for `format`.
    func predictedExportURL(for format: RecordingExportFormat) -> URL {
        switch format {
        case .mp4:
            RecordingFileNaming.zoomedExportURL(for: masterVideoURL)
        case .gif:
            RecordingFileNaming.gifExportURL(for: masterVideoURL)
        }
    }

    var estimatedGIFFrameCount: Int {
        project.gifConfig.estimatedFrameCount(forDuration: trimmedDuration)
    }

    var isGIFClipLong: Bool {
        trimmedDuration > RecordingGIFExportConfig.recommendedMaxDurationSeconds
    }

    var gifMaxDurationSeconds: Double {
        project.gifConfig.effectiveMaxDurationSeconds
    }

    var exceedsGIFDurationCap: Bool {
        project.gifConfig.exceedsDurationCap(forDuration: trimmedDuration)
    }

    var isExportBlocked: Bool {
        exportFormat == .gif && exceedsGIFDurationCap
    }

    /// Planner config for this recording: the project's zoom style/sensitivity over the global default.
    var effectivePlannerConfig: ZoomPlannerConfig {
        project.plannerConfig(base: defaultConfig.plannerConfig)
    }

    var zoomStyle: ZoomStyle {
        effectivePlannerConfig.style
    }

    var zoomSensitivity: ZoomSensitivity {
        project.zoomSensitivity ?? defaultConfig.plannerConfig.sensitivity
    }

    /// Duration of one video frame at the recording's frame rate (← / → step).
    var frameDuration: Double {
        1.0 / max(1.0, frameRate)
    }

    var isInteractiveEditActive: Bool {
        interactiveStartProject != nil
    }

    var canAddZoomSegment: Bool {
        isLoaded && RecordingTimelineEditor.hasAvailableSegmentGap(in: project, totalDuration: totalDuration)
    }

    var addZoomHelpText: String {
        if !isLoaded {
            "Add a zoom segment at the playhead (Z)"
        } else if totalDuration < RecordingTimelineEditor.minSegmentDuration {
            "Recording is too short to add a zoom segment"
        } else if !RecordingTimelineEditor.hasAvailableSegmentGap(in: project, totalDuration: totalDuration) {
            "No room left on the timeline — shorten or delete a zoom segment first"
        } else {
            "Add a zoom segment at the playhead (Z)"
        }
    }

    var hasRecordedShortcuts: Bool {
        !(eventLog?.shortcutEvents?.isEmpty ?? true)
    }

    var recordedShortcutCount: Int {
        eventLog?.shortcutEvents?.count ?? 0
    }

    // MARK: - Loading & Teardown

    func load() async {
        loadErrorMessage = nil
        eventLogErrorMessage = nil
        isEventLogMissing = false
        projectFileErrorMessage = nil
        isSavingDisabled = false
        isLoaded = false

        let masterURL = masterVideoURL
        let sidecarURL = eventLogURL
        let projectURL = projectFileURL
        let fallbackConfig = defaultConfig

        do {
            let loaded = try await Self.loadAssetsOffMain(
                masterURL: masterURL,
                eventLogURL: sidecarURL,
                projectURL: projectURL
            )
            guard !Task.isCancelled, !isTornDown else { return }

            switch loaded.eventLogResult {
            case let .loaded(log):
                self.eventLog = log
                self.eventLogErrorMessage = nil
                self.isEventLogMissing = false
            case .missing:
                self.eventLog = nil
                self.eventLogErrorMessage = nil
                self.isEventLogMissing = true
            case let .unreadable(message):
                self.eventLog = nil
                self.eventLogErrorMessage = message
                self.isEventLogMissing = false
            }

            self.totalDuration = loaded.duration.seconds
            self.assetDuration = loaded.duration
            self.sourceSize = loaded.naturalSize
            self.frameRate = RecordingRenderPlan.resolveFrameRate(
                eventLog: self.eventLog,
                trackFrameRate: loaded.frameRate
            )
            self.videoTrackID = loaded.videoTrackID
            self.hasAudioTrack = loaded.hasAudioTrack

            switch loaded.savedProjectResult {
            case let .loaded(restored):
                self.project = restored.clamped(to: loaded.duration.seconds)
                self.projectFileErrorMessage = nil
                self.isSavingDisabled = false
            case .missing:
                self.project = RecordingEditProject.initial(
                    duration: loaded.duration.seconds,
                    eventLog: self.eventLog,
                    defaultConfig: fallbackConfig
                )
                self.projectFileErrorMessage = nil
                self.isSavingDisabled = false
            case let .unreadable(message):
                self.project = RecordingEditProject.initial(
                    duration: loaded.duration.seconds,
                    eventLog: self.eventLog,
                    defaultConfig: fallbackConfig
                )
                self.projectFileErrorMessage = message
                self.isSavingDisabled = true
                self.hasUnsavedChanges = false
            }
            self.selectedSegmentID = nil
            self.currentTime = self.project.trimRange.startTime

            let (playerItem, plan) = try await RecordingVideoCompositionBuilder.makePreviewPlayerItem(
                videoURL: masterURL,
                eventLog: self.eventLog,
                overrideSegments: self.project.segments,
                config: self.project.exportConfig(plannerConfig: self.effectivePlannerConfig)
            )
            guard !Task.isCancelled, !isTornDown else { return }

            self.renderPlan = plan
            applyTrimPlaybackBounds(to: playerItem)
            player.replaceCurrentItem(with: playerItem)
            if self.currentTime > 0.001 {
                let target = CMTime(seconds: self.currentTime, preferredTimescale: 600)
                await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                guard !Task.isCancelled, !isTornDown else { return }
            }

            installPlayerObservers(for: playerItem)
            self.isLoaded = true
            startMediaGeneration()
        } catch {
            if !Task.isCancelled, !isTornDown {
                loadErrorMessage = error.localizedDescription
            }
        }
    }

    /// Populates the model synchronously without touching disk or AVFoundation (used for unit tests and offscreen snapshots).
    func configureForTesting(
        duration: Double,
        sourceSize: CGSize = CGSize(width: 1920, height: 1080),
        eventLog: RecordingEventLog? = nil,
        project: RecordingEditProject? = nil,
        thumbnails: [CGImage] = [],
        waveformSamples: [Float] = []
    ) {
        self.eventLog = eventLog
        self.totalDuration = max(0.0, duration)
        self.assetDuration = CMTime(seconds: max(0.0, duration), preferredTimescale: 600)
        self.sourceSize = sourceSize
        self.hasAudioTrack = !waveformSamples.isEmpty
        self.thumbnails = thumbnails
        self.waveformSamples = waveformSamples
        self.project = (project ?? RecordingEditProject.initial(
            duration: duration,
            eventLog: eventLog,
            defaultConfig: defaultConfig
        )).clamped(to: duration)
        self.selectedSegmentID = nil
        self.currentTime = self.project.trimRange.startTime
        self.renderPlan = RecordingRenderPlan.make(
            eventLog: eventLog,
            overrideSegments: self.project.segments,
            sourceSize: sourceSize,
            duration: duration,
            frameRate: frameRate,
            config: self.project.exportConfig(plannerConfig: effectivePlannerConfig)
        )
        self.isLoaded = true
    }

    func tearDown(undoManager: UndoManager? = nil) {
        isTornDown = true
        pause()
        interactiveStartProject = nil
        interactiveStartSelection = nil
        autoSaveTask?.cancel()
        autoSaveTask = nil
        if hasUnsavedChanges {
            saveProjectNow()
        }
        let activeUndoManager = undoManager ?? observedUndoManager
        stopObservingUndoManager()
        activeUndoManager?.removeAllActions(withTarget: self)
        syncUndoState(from: activeUndoManager)
        stopObservingLibraryChanges()
        mediaTask?.cancel()
        mediaTask = nil
        seekRefreshTask?.cancel()
        seekRefreshTask = nil
        endObserverTask?.cancel()
        endObserverTask = nil
        exportGeneration &+= 1
        exportTask?.cancel()
        exportTask = nil
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }
        player.replaceCurrentItem(with: nil)
    }

    // MARK: - Playback & J/K/L Transport

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            playForward()
        }
    }

    func playForward() {
        guard isLoaded, totalDuration > 0 else { return }
        if currentTime < project.trimRange.startTime - 0.02 || currentTime >= project.trimRange.endTime - 0.05 {
            seek(to: project.trimRange.startTime, exact: true)
        }
        playbackRate = 1.0
        isPlaying = true
        player.playImmediately(atRate: 1.0)
    }

    func pause() {
        player.pause()
        playbackRate = 0.0
        isPlaying = false
    }

    /// J key: step into or accelerate reverse playback (`-1× → -2× → -4×`).
    func shuttleBackward() {
        guard isLoaded, totalDuration > 0 else { return }
        if currentTime <= project.trimRange.startTime + 0.03 {
            seek(to: project.trimRange.endTime, exact: true)
        }
        let nextRate: Float
        if playbackRate >= 0 {
            nextRate = -Self.shuttleRates[0]
        } else if let idx = Self.shuttleRates.firstIndex(of: -playbackRate), idx + 1 < Self.shuttleRates.count {
            nextRate = -Self.shuttleRates[idx + 1]
        } else {
            nextRate = -Self.shuttleRates[Self.shuttleRates.count - 1]
        }
        playbackRate = nextRate
        isPlaying = true
        player.rate = nextRate
    }

    /// L key: step into or accelerate forward playback (`1× → 2× → 4×`).
    func shuttleForward() {
        guard isLoaded, totalDuration > 0 else { return }
        if currentTime >= project.trimRange.endTime - 0.05 || currentTime < project.trimRange.startTime - 0.02 {
            seek(to: project.trimRange.startTime, exact: true)
        }
        let nextRate: Float
        if playbackRate <= 0 {
            nextRate = Self.shuttleRates[0]
        } else if let idx = Self.shuttleRates.firstIndex(of: playbackRate), idx + 1 < Self.shuttleRates.count {
            nextRate = Self.shuttleRates[idx + 1]
        } else {
            nextRate = Self.shuttleRates[Self.shuttleRates.count - 1]
        }
        playbackRate = nextRate
        isPlaying = true
        player.rate = nextRate
    }

    func step(byFrames frames: Int) {
        step(bySeconds: Double(frames) * frameDuration)
    }

    func step(bySeconds delta: Double) {
        pause()
        let clamped = min(max(currentTime + delta, 0.0), totalDuration)
        seek(to: clamped, exact: true)
    }

    func seek(to seconds: Double, exact: Bool = false) {
        let clamped = min(max(seconds.isFinite ? seconds : 0.0, 0.0), totalDuration)
        currentTime = clamped
        guard player.currentItem != nil else { return }

        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        if exact {
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        } else {
            let tolerance = CMTime(seconds: 0.03, preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance)
        }
    }

    // MARK: - Timeline Segment Editing

    func selectSegment(_ id: UUID?) {
        selectedSegmentID = id
    }

    func selectTrim() {
        selectedSegmentID = nil
        isTrimSelected = true
    }

    func clearSelection() {
        selectedSegmentID = nil
        isTrimSelected = false
    }

    @discardableResult
    func addSegmentAtPlayhead(undoManager: UndoManager?) -> ZoomSegment? {
        let previousProject = project
        let previousSelection = selectedSegmentID
        let focus = defaultFocusAt(time: currentTime)
        let result = RecordingTimelineEditor.addSegment(
            at: currentTime,
            zoomLevel: defaultConfig.plannerConfig.zoomLevel,
            focus: focus,
            in: project,
            totalDuration: totalDuration
        )
        guard let inserted = result.insertedSegment else { return nil }

        project = result.project
        selectedSegmentID = inserted.id
        if !inserted.contains(time: currentTime) {
            seek(to: inserted.startTime, exact: true)
        }
        finishMutation(
            previousProject: previousProject,
            previousSelection: previousSelection,
            actionName: "Add Zoom Segment",
            undoManager: undoManager
        )
        return inserted
    }

    func deleteSegment(id: UUID, undoManager: UndoManager?) {
        guard project.segments.contains(where: { $0.id == id }) else { return }
        let previousProject = project
        let previousSelection = selectedSegmentID
        project = RecordingTimelineEditor.deleteSegment(id: id, in: project)
        if selectedSegmentID == id {
            selectedSegmentID = nil
        }
        finishMutation(
            previousProject: previousProject,
            previousSelection: previousSelection,
            actionName: "Delete Zoom Segment",
            undoManager: undoManager
        )
    }

    func deleteSelectedSegment(undoManager: UndoManager?) {
        guard let selectedSegmentID else { return }
        deleteSegment(id: selectedSegmentID, undoManager: undoManager)
    }

    func beginInteractiveEdit() {
        guard interactiveStartProject == nil else { return }
        interactiveStartProject = project
        interactiveStartSelection = selectedSegmentID
    }

    func commitInteractiveEdit(actionName: String, undoManager: UndoManager?) {
        guard let previousProject = interactiveStartProject else { return }
        let previousSelection = interactiveStartSelection
        interactiveStartProject = nil
        interactiveStartSelection = nil

        guard project != previousProject else { return }
        finishMutation(
            previousProject: previousProject,
            previousSelection: previousSelection,
            actionName: actionName,
            undoManager: undoManager
        )
    }

    func previewMoveSegment(id: UUID, toStartTime startTime: Double) {
        let updated = RecordingTimelineEditor.moveSegment(
            id: id,
            toStartTime: startTime,
            in: project,
            totalDuration: totalDuration
        )
        guard updated != project else { return }
        project = updated
        applyLiveCompositionUpdate()
    }

    func previewResizeSegmentStart(id: UUID, to startTime: Double) {
        let updated = RecordingTimelineEditor.resizeSegmentStart(
            id: id,
            to: startTime,
            in: project,
            totalDuration: totalDuration
        )
        guard updated != project else { return }
        project = updated
        applyLiveCompositionUpdate()
    }

    func previewResizeSegmentEnd(id: UUID, to endTime: Double) {
        let updated = RecordingTimelineEditor.resizeSegmentEnd(
            id: id,
            to: endTime,
            in: project,
            totalDuration: totalDuration
        )
        guard updated != project else { return }
        project = updated
        applyLiveCompositionUpdate()
    }

    func setSegmentZoomLevel(_ zoomLevel: Double, for id: UUID, undoManager: UndoManager?, isInteractive: Bool = false) {
        let updated = RecordingTimelineEditor.updateSegmentZoomLevel(id: id, zoomLevel: zoomLevel, in: project)
        guard updated != project else { return }
        if isInteractive {
            project = updated
            applyLiveCompositionUpdate()
        } else {
            applyDiscreteEdit(actionName: "Change Zoom Level", undoManager: undoManager) { _ in updated }
        }
    }

    func setSegmentFocus(_ focus: ZoomFocusPoint, for id: UUID, undoManager: UndoManager?) {
        applyDiscreteEdit(actionName: "Set Zoom Focus", undoManager: undoManager) { current in
            RecordingTimelineEditor.updateSegmentFocus(id: id, focus: focus, in: current)
        }
    }

    /// Handles a click inside the preview video content rect (`[0, 1] × [0, 1]`) to set focus for the selected or active zoom segment.
    @discardableResult
    func handlePreviewClick(normalizedPoint: ZoomFocusPoint, undoManager: UndoManager?) -> Bool {
        let targetID = selectedSegmentID ?? activeSegmentAtPlayhead?.id
        guard let targetID else { return false }
        selectedSegmentID = targetID
        let videoFocus = RecordingTimelineEditor.focusPointFromPreviewTap(
            normalizedPoint: normalizedPoint,
            cameraRect: currentCameraRect
        )
        setSegmentFocus(videoFocus, for: targetID, undoManager: undoManager)
        return true
    }

    /// Auto-detects zoom segments from recorded activity while keeping manual and user-edited segments.
    func autoDetectSegments(undoManager: UndoManager?) {
        applyDiscreteEdit(actionName: Self.autoDetectUndoActionName, undoManager: undoManager) { current in
            RecordingTimelineEditor.replanAutoSegments(
                eventLog: eventLog,
                plannerConfig: effectivePlannerConfig,
                in: current,
                totalDuration: totalDuration
            )
        }
        if let selectedSegmentID, !project.segments.contains(where: { $0.id == selectedSegmentID }) {
            self.selectedSegmentID = nil
        }
    }

    // MARK: - Trim Editing

    func previewTrimStart(_ startTime: Double) {
        let updated = RecordingTimelineEditor.setTrimStart(startTime, in: project, totalDuration: totalDuration)
        guard updated != project else { return }
        project = updated
        applyTrimPlaybackBounds(to: player.currentItem)
        seek(to: updated.trimRange.startTime, exact: false)
    }

    func previewTrimEnd(_ endTime: Double) {
        let updated = RecordingTimelineEditor.setTrimEnd(endTime, in: project, totalDuration: totalDuration)
        guard updated != project else { return }
        project = updated
        applyTrimPlaybackBounds(to: player.currentItem)
        seek(to: updated.trimRange.endTime, exact: false)
    }

    /// I key: moves trim in to the playhead.
    func setTrimInAtPlayhead(undoManager: UndoManager?) {
        let time = currentTime
        applyDiscreteEdit(actionName: "Set Trim In", undoManager: undoManager) { current in
            RecordingTimelineEditor.setTrimStart(time, in: current, totalDuration: totalDuration)
        }
    }

    /// O key: moves trim out to the playhead.
    func setTrimOutAtPlayhead(undoManager: UndoManager?) {
        let time = currentTime
        applyDiscreteEdit(actionName: "Set Trim Out", undoManager: undoManager) { current in
            RecordingTimelineEditor.setTrimEnd(time, in: current, totalDuration: totalDuration)
        }
    }

    func resetTrim(undoManager: UndoManager?) {
        applyDiscreteEdit(actionName: "Reset Trim", undoManager: undoManager) { current in
            RecordingTimelineEditor.resetTrim(in: current, totalDuration: totalDuration)
        }
    }

    // MARK: - Style & Export Settings

    /// Switches this recording's zoom style, re-planning auto segments while keeping manual / user-edited ones.
    func setZoomStyle(_ style: ZoomStyle, undoManager: UndoManager?) {
        guard style != zoomStyle else { return }
        applyZoomPlanning(actionName: "Change Zoom Style", undoManager: undoManager) { next in
            next.zoomStyle = style
        }
    }

    /// Changes Clicks only sensitivity for this recording and re-plans auto segments.
    func setZoomSensitivity(_ sensitivity: ZoomSensitivity, undoManager: UndoManager?) {
        guard sensitivity != zoomSensitivity else { return }
        applyZoomPlanning(actionName: "Change Zoom Sensitivity", undoManager: undoManager) { next in
            next.zoomSensitivity = sensitivity
        }
    }

    private func applyZoomPlanning(
        actionName: String,
        undoManager: UndoManager?,
        change: (inout RecordingEditProject) -> Void
    ) {
        let base = defaultConfig.plannerConfig
        applyDiscreteEdit(actionName: actionName, undoManager: undoManager) { current in
            var next = current
            change(&next)
            return RecordingTimelineEditor.replanAutoSegments(
                eventLog: eventLog,
                plannerConfig: next.plannerConfig(base: base),
                in: next,
                totalDuration: totalDuration
            )
        }
        if let selectedSegmentID, !project.segments.contains(where: { $0.id == selectedSegmentID }) {
            self.selectedSegmentID = nil
        }
    }

    func setAutoZoomEnabled(_ enabled: Bool, undoManager: UndoManager?) {
        applyDiscreteEdit(actionName: enabled ? "Enable Zoom" : "Disable Zoom", undoManager: undoManager) { current in
            var next = current
            next.autoZoomEnabled = enabled
            return next
        }
    }

    func setCursorSize(_ size: RecordingCursorSize, undoManager: UndoManager?) {
        applyDiscreteEdit(actionName: "Change Cursor Size", undoManager: undoManager) { current in
            var next = current
            next.cursorStyle.size = size
            return next
        }
    }

    func setClickHighlight(_ enabled: Bool, undoManager: UndoManager?) {
        applyDiscreteEdit(actionName: "Toggle Click Highlight", undoManager: undoManager) { current in
            var next = current
            next.cursorStyle.showClickHighlight = enabled
            return next
        }
    }

    func setHideIdleCursor(_ enabled: Bool, undoManager: UndoManager?) {
        applyDiscreteEdit(actionName: "Toggle Idle Cursor", undoManager: undoManager) { current in
            var next = current
            next.cursorStyle.hideWhenIdle = enabled
            return next
        }
    }

    func setShowKeyboardShortcuts(_ enabled: Bool, undoManager: UndoManager?) {
        applyDiscreteEdit(
            actionName: enabled ? "Show Key Overlay" : "Hide Key Overlay",
            undoManager: undoManager
        ) { current in
            var next = current
            next.showKeyboardShortcuts = enabled
            return next
        }
    }

    func setFrameStyleEnabled(_ enabled: Bool, undoManager: UndoManager?) {
        applyDiscreteEdit(actionName: "Toggle Frame Style", undoManager: undoManager) { current in
            var next = current
            next.frameStyle.isEnabled = enabled
            return next
        }
    }

    func setFrameBackground(_ background: RecordingFrameStyle.Background, undoManager: UndoManager?) {
        applyDiscreteEdit(actionName: "Change Background", undoManager: undoManager) { current in
            var next = current
            next.frameStyle.isEnabled = true
            next.frameStyle.background = background
            return next
        }
    }

    func previewFramePadding(_ paddingFraction: Double) {
        let clamped = min(max(paddingFraction.isFinite ? paddingFraction : project.frameStyle.paddingFraction, 0.0), 0.20)
        guard abs(clamped - project.frameStyle.paddingFraction) > 1e-9 else { return }
        project.frameStyle.paddingFraction = clamped
        applyLiveCompositionUpdate()
    }

    func setFramePadding(_ paddingFraction: Double, undoManager: UndoManager?) {
        let clamped = min(max(paddingFraction.isFinite ? paddingFraction : project.frameStyle.paddingFraction, 0.0), 0.20)
        guard abs(clamped - project.frameStyle.paddingFraction) > 1e-9 else { return }
        applyDiscreteEdit(actionName: "Adjust Padding", undoManager: undoManager) { current in
            var next = current
            next.frameStyle.paddingFraction = clamped
            return next
        }
    }

    func previewFrameCornerRadius(_ radius: Double) {
        let clamped = min(max(radius.isFinite ? radius : project.frameStyle.cornerRadius, 0.0), 36.0)
        guard abs(clamped - project.frameStyle.cornerRadius) > 1e-9 else { return }
        project.frameStyle.cornerRadius = clamped
        applyLiveCompositionUpdate()
    }

    func setFrameCornerRadius(_ radius: Double, undoManager: UndoManager?) {
        let clamped = min(max(radius.isFinite ? radius : project.frameStyle.cornerRadius, 0.0), 36.0)
        guard abs(clamped - project.frameStyle.cornerRadius) > 1e-9 else { return }
        applyDiscreteEdit(actionName: "Adjust Corner Radius", undoManager: undoManager) { current in
            var next = current
            next.frameStyle.cornerRadius = clamped
            return next
        }
    }

    func previewFrameShadowRadius(_ radius: Double) {
        let clamped = min(max(radius.isFinite ? radius : project.frameStyle.shadowRadius, 0.0), 40.0)
        guard abs(clamped - project.frameStyle.shadowRadius) > 1e-9 else { return }
        project.frameStyle.shadowRadius = clamped
        applyLiveCompositionUpdate()
    }

    func setFrameShadowRadius(_ radius: Double, undoManager: UndoManager?) {
        let clamped = min(max(radius.isFinite ? radius : project.frameStyle.shadowRadius, 0.0), 40.0)
        guard abs(clamped - project.frameStyle.shadowRadius) > 1e-9 else { return }
        applyDiscreteEdit(actionName: "Adjust Shadow", undoManager: undoManager) { current in
            var next = current
            next.frameStyle.shadowRadius = clamped
            return next
        }
    }

    func setExportCodec(_ codec: RecordingExportCodec) {
        guard project.exportCodec != codec else { return }
        project.exportCodec = codec
        hasUnsavedChanges = true
        scheduleAutoSave()
    }

    func setExportResolution(_ resolution: RecordingExportResolution) {
        guard project.exportResolution != resolution else { return }
        project.exportResolution = resolution
        hasUnsavedChanges = true
        applyLiveCompositionUpdate()
        scheduleAutoSave()
    }

    func setGIFMaxWidth(_ width: Int) {
        let clamped = min(max(width, RecordingGIFExportConfig.minWidth), RecordingGIFExportConfig.maxAllowedWidth)
        guard project.gifConfig.maxWidth != clamped else { return }
        project.gifConfig.maxWidth = clamped
        hasUnsavedChanges = true
        scheduleAutoSave()
    }

    func setGIFFrameRate(_ fps: Int) {
        let clamped = min(max(fps, RecordingGIFExportConfig.minFrameRate), RecordingGIFExportConfig.maxAllowedFrameRate)
        guard project.gifConfig.frameRate != clamped else { return }
        project.gifConfig.frameRate = clamped
        hasUnsavedChanges = true
        scheduleAutoSave()
    }

    // MARK: - Undo / Redo & Persistence

    func observeUndoManager(_ undoManager: UndoManager?) {
        syncUndoState(from: undoManager)
        guard observedUndoManager !== undoManager else { return }
        stopObservingUndoManager()
        observedUndoManager = undoManager
        guard let undoManager else { return }

        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            .NSUndoManagerDidUndoChange,
            .NSUndoManagerDidRedoChange,
            .NSUndoManagerDidCloseUndoGroup,
            .NSUndoManagerCheckpoint,
        ]
        undoObserverTokens = names.map { name in
            center.addObserver(forName: name, object: undoManager, queue: .main) { [weak self, weak undoManager] _ in
                MainActor.assumeIsolated {
                    self?.syncUndoState(from: undoManager)
                }
            }
        }
    }

    func syncUndoState(from undoManager: UndoManager?) {
        canUndo = undoManager?.canUndo ?? false
        canRedo = undoManager?.canRedo ?? false
    }

    func performUndo(using undoManager: UndoManager?) {
        undoManager?.undo()
        syncUndoState(from: undoManager)
    }

    func performRedo(using undoManager: UndoManager?) {
        undoManager?.redo()
        syncUndoState(from: undoManager)
    }

    func saveProjectNow() {
        guard persistsToDisk, !isSavingDisabled, !wasMasterTrashed else { return }
        autoSaveTask?.cancel()
        autoSaveTask = nil
        let fm = FileManager.default
        guard fm.fileExists(atPath: masterVideoURL.path(percentEncoded: false)) else {
            return
        }
        var snapshot = project
        snapshot.updatedAt = .now
        do {
            try snapshot.saveAtomically(to: projectFileURL)
            project.updatedAt = snapshot.updatedAt
            hasUnsavedChanges = false
            saveErrorMessage = nil
            isSaveErrorPresented = false
        } catch {
            saveErrorMessage = "Could not save edits: \(error.localizedDescription)"
            isSaveErrorPresented = true
        }
    }

    /// Backs up an unreadable `.macsnap-edit.json` to `<name>.macsnap-edit.json.bak` and re-enables saving.
    @discardableResult
    func startFreshProject() -> URL? {
        let fm = FileManager.default
        var backupDestination: URL?
        if fm.fileExists(atPath: projectFileURL.path(percentEncoded: false)) {
            let target = Self.projectBackupURL(for: projectFileURL)
            do {
                try fm.moveItem(at: projectFileURL, to: target)
                backupDestination = target
            } catch {
                saveErrorMessage = "Could not back up existing edit project: \(error.localizedDescription)"
                isSaveErrorPresented = true
                return nil
            }
        }
        isSavingDisabled = false
        projectFileErrorMessage = nil
        saveProjectNow()
        return backupDestination
    }

    nonisolated static func projectBackupURL(for projectURL: URL) -> URL {
        let fm = FileManager.default
        let folder = projectURL.deletingLastPathComponent()
        let fileName = projectURL.lastPathComponent
        let firstCandidate = folder.appending(path: "\(fileName).bak")
        if !fm.fileExists(atPath: firstCandidate.path(percentEncoded: false)) {
            return firstCandidate
        }
        var suffix = 2
        while true {
            let candidate = folder.appending(path: "\(fileName).bak.\(suffix)")
            if !fm.fileExists(atPath: candidate.path(percentEncoded: false)) {
                return candidate
            }
            suffix += 1
        }
    }

    /// Updates editor file references when the open recording is renamed in Library.
    func handleMasterFileRenamed(to newMasterURL: URL) {
        masterVideoURL = newMasterURL
        eventLogURL = RecordingFileNaming.eventsSidecarURL(for: newMasterURL)
        projectFileURL = RecordingFileNaming.editProjectSidecarURL(for: newMasterURL)
    }

    /// Stops playback/autosave/export and requests closing the editor when the recording is trashed in Library.
    func handleMasterFileTrashed() {
        wasMasterTrashed = true
        hasUnsavedChanges = false
        autoSaveTask?.cancel()
        autoSaveTask = nil
        cancelExport()
        pause()
        onRequestClose?()
    }

    func dismissSaveError() {
        saveErrorMessage = nil
        isSaveErrorPresented = false
    }

    // MARK: - Export (MP4 & GIF)

    func startExport(allowWithoutEventLog: Bool = false) {
        guard !exportPhase.isExporting, isLoaded, !wasMasterTrashed else { return }

        if hasUnsavedChanges {
            saveProjectNow()
        }

        exportGeneration &+= 1
        let generation = exportGeneration

        let format = exportFormat
        let masterURL = masterVideoURL
        let sidecarURL = eventLogURL
        let segments = project.segments
        let trim = project.trimRange
        let renderConfig = project.exportConfig(plannerConfig: effectivePlannerConfig)
        let gifConfig = project.gifConfig

        exportPhase = .exporting(progress: 0.0, format: format)

        let reportProgress: @Sendable (Double) -> Void = { [weak self] progress in
            Task { @MainActor in
                guard let self, self.exportGeneration == generation, self.exportPhase.isExporting else { return }
                self.exportPhase = .exporting(progress: progress, format: format)
            }
        }

        exportTask?.cancel()
        exportTask = Task { @concurrent [weak self] in
            do {
                let result: RecordingExportResult
                switch format {
                case .mp4:
                    result = try await RecordingExporter.export(
                        masterVideoURL: masterURL,
                        eventLogURL: sidecarURL,
                        overrideSegments: segments,
                        trimRange: trim,
                        config: renderConfig,
                        allowExportWithoutEventLog: allowWithoutEventLog,
                        onProgress: reportProgress
                    )
                case .gif:
                    result = try await RecordingGIFExporter.export(
                        masterVideoURL: masterURL,
                        eventLogURL: sidecarURL,
                        overrideSegments: segments,
                        trimRange: trim,
                        renderConfig: renderConfig,
                        gifConfig: gifConfig,
                        allowExportWithoutEventLog: allowWithoutEventLog,
                        onProgress: reportProgress
                    )
                }

                await MainActor.run {
                    guard let self, self.exportGeneration == generation else { return }
                    self.exportPhase = .completed(result, format: format)
                    self.exportTask = nil
                    self.onExportCompleted?(result, format)
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard let self, self.exportGeneration == generation else { return }
                    self.exportPhase = .idle
                    self.exportTask = nil
                }
            } catch RecordingExportError.cancelled {
                await MainActor.run {
                    guard let self, self.exportGeneration == generation else { return }
                    self.exportPhase = .idle
                    self.exportTask = nil
                }
            } catch let error as RecordingExportError where error.isEventLogError {
                await MainActor.run {
                    guard let self, self.exportGeneration == generation else { return }
                    self.exportPhase = .eventLogError(error.localizedDescription)
                    self.exportTask = nil
                }
            } catch {
                await MainActor.run {
                    guard let self, self.exportGeneration == generation else { return }
                    self.exportPhase = .failed(error.localizedDescription)
                    self.exportTask = nil
                }
            }
        }
    }

    func cancelExport() {
        exportGeneration &+= 1
        exportTask?.cancel()
        exportTask = nil
        if exportPhase.isExporting {
            exportPhase = .idle
        }
    }

    func resetExportPhase() {
        guard !exportPhase.isExporting else { return }
        exportPhase = .idle
    }

    func revealExportedResult() {
        guard case let .completed(result, _) = exportPhase else { return }
        NSWorkspace.shared.activateFileViewerSelecting([result.outputURL])
    }

    func openExportedResult() {
        guard case let .completed(result, _) = exportPhase else { return }
        NSWorkspace.shared.open(result.outputURL)
    }

    // MARK: - Private Helpers

    private func applyDiscreteEdit(
        actionName: String,
        undoManager: UndoManager?,
        transform: (RecordingEditProject) -> RecordingEditProject
    ) {
        let previousProject = project
        let previousSelection = selectedSegmentID
        let nextProject = transform(project)
        guard nextProject != previousProject else { return }
        project = nextProject
        finishMutation(
            previousProject: previousProject,
            previousSelection: previousSelection,
            actionName: actionName,
            undoManager: undoManager
        )
    }

    private func finishMutation(
        previousProject: RecordingEditProject,
        previousSelection: UUID?,
        actionName: String,
        undoManager: UndoManager?
    ) {
        if !isApplyingUndoRedo {
            registerUndo(
                previousProject: previousProject,
                previousSelection: previousSelection,
                actionName: actionName,
                undoManager: undoManager
            )
        }
        applyLiveCompositionUpdate()
        applyTrimPlaybackBounds(to: player.currentItem)
        hasUnsavedChanges = true
        scheduleAutoSave()
        syncUndoState(from: undoManager)
    }

    private func registerUndo(
        previousProject: RecordingEditProject,
        previousSelection: UUID?,
        actionName: String,
        undoManager: UndoManager?
    ) {
        guard let undoManager else { return }
        let needsManualGroup = !undoManager.groupsByEvent && undoManager.groupingLevel == 0
        if needsManualGroup {
            undoManager.beginUndoGrouping()
        }
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                let currentSnapshot = target.project
                let currentSelection = target.selectedSegmentID
                target.interactiveStartProject = nil
                target.interactiveStartSelection = nil
                target.isApplyingUndoRedo = true
                target.project = previousProject
                target.selectedSegmentID = previousSelection
                target.isApplyingUndoRedo = false

                target.registerUndo(
                    previousProject: currentSnapshot,
                    previousSelection: currentSelection,
                    actionName: actionName,
                    undoManager: undoManager
                )
                target.applyLiveCompositionUpdate()
                target.applyTrimPlaybackBounds(to: target.player.currentItem)
                target.hasUnsavedChanges = true
                target.scheduleAutoSave()
                target.syncUndoState(from: undoManager)
            }
        }
        undoManager.setActionName(actionName)
        if needsManualGroup {
            undoManager.endUndoGrouping()
        }
    }

    private func applyLiveCompositionUpdate() {
        let plan = RecordingRenderPlan.make(
            eventLog: eventLog,
            overrideSegments: project.segments,
            sourceSize: sourceSize,
            duration: totalDuration,
            frameRate: frameRate,
            config: project.exportConfig(plannerConfig: effectivePlannerConfig)
        )
        self.renderPlan = plan

        guard let playerItem = player.currentItem, let videoTrackID else { return }
        let composition = RecordingVideoCompositionBuilder.makeVideoComposition(
            videoTrackID: videoTrackID,
            duration: assetDuration,
            renderPlan: plan
        )
        playerItem.videoComposition = composition

        if !isPlaying {
            refreshPausedFrame()
        }
    }

    private func refreshPausedFrame() {
        seekRefreshTask?.cancel()
        let time = CMTime(seconds: currentTime, preferredTimescale: 600)
        seekRefreshTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    private func applyTrimPlaybackBounds(to playerItem: AVPlayerItem?) {
        guard let playerItem, totalDuration > 0 else { return }
        let trim = project.trimRange.clamped(to: totalDuration)
        playerItem.forwardPlaybackEndTime = CMTime(seconds: trim.endTime, preferredTimescale: 600)
        playerItem.reversePlaybackEndTime = CMTime(seconds: trim.startTime, preferredTimescale: 600)
    }

    private func scheduleAutoSave() {
        guard persistsToDisk, !isSavingDisabled, !wasMasterTrashed else { return }
        autoSaveTask?.cancel()
        autoSaveTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.autoSaveDebounceDuration)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.saveProjectNow()
        }
    }

    private func stopObservingUndoManager() {
        let center = NotificationCenter.default
        for token in undoObserverTokens {
            center.removeObserver(token)
        }
        undoObserverTokens.removeAll()
        observedUndoManager = nil
    }

    private func startObservingLibraryChanges() {
        let center = NotificationCenter.default
        let renameToken = center.addObserver(
            forName: LibraryFileOperations.didRenameCaptureNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let oldURL = notification.userInfo?[LibraryFileOperations.oldURLUserInfoKey] as? URL
            let newURL = notification.userInfo?[LibraryFileOperations.newURLUserInfoKey] as? URL
            MainActor.assumeIsolated {
                guard let self, let oldURL, let newURL,
                      self.masterVideoURL.standardizedFileURL == oldURL.standardizedFileURL else {
                    return
                }
                self.handleMasterFileRenamed(to: newURL)
            }
        }
        let trashToken = center.addObserver(
            forName: LibraryFileOperations.didTrashCapturesNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let trashedURLs = notification.userInfo?[LibraryFileOperations.trashedURLsUserInfoKey] as? [URL]
            MainActor.assumeIsolated {
                guard let self, let trashedURLs else { return }
                let currentStandardized = self.masterVideoURL.standardizedFileURL
                if trashedURLs.contains(where: { $0.standardizedFileURL == currentStandardized }) {
                    self.handleMasterFileTrashed()
                }
            }
        }
        libraryObserverTokens = [renameToken, trashToken]
    }

    private func stopObservingLibraryChanges() {
        let center = NotificationCenter.default
        for token in libraryObserverTokens {
            center.removeObserver(token)
        }
        libraryObserverTokens.removeAll()
    }

    private func installPlayerObservers(for playerItem: AVPlayerItem) {
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }

        let interval = CMTime(value: 1, timescale: 30)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                let seconds = (time.isValid && time.seconds.isFinite) ? max(0.0, time.seconds) : 0.0
                self.currentTime = min(seconds, self.totalDuration)
                let rate = self.player.rate
                self.playbackRate = rate
                self.isPlaying = abs(rate) > 0.001

                if rate > 0, self.currentTime >= self.project.trimRange.endTime - 0.015 {
                    self.pause()
                    self.currentTime = self.project.trimRange.endTime
                } else if rate < 0, self.currentTime <= self.project.trimRange.startTime + 0.015 {
                    self.pause()
                    self.currentTime = self.project.trimRange.startTime
                }
            }
        }

        endObserverTask?.cancel()
        endObserverTask = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(
                named: AVPlayerItem.didPlayToEndTimeNotification,
                object: playerItem
            ) {
                guard !Task.isCancelled else { break }
                self?.pause()
            }
        }
    }

    private func startMediaGeneration() {
        mediaTask?.cancel()
        isLoadingMedia = true
        let url = masterVideoURL
        let duration = totalDuration
        let shouldLoadAudio = hasAudioTrack

        mediaTask = Task { @concurrent [weak self] in
            async let thumbs = RecordingTimelineThumbnails.generate(for: url, duration: duration)
            async let wave: [Float] = shouldLoadAudio
                ? RecordingAudioWaveformGenerator.generate(for: url)
                : []
            let (generatedThumbs, generatedWave) = await (thumbs, wave)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.thumbnails = generatedThumbs
                self.waveformSamples = generatedWave
                self.isLoadingMedia = false
            }
        }
    }

    private func defaultFocusAt(time: Double) -> ZoomFocusPoint {
        guard let eventLog,
              sourceSize.width > 0,
              sourceSize.height > 0,
              let sample = eventLog.cursorSamples.last(where: { $0.t <= time && $0.inside }) else {
            return .center
        }
        return ZoomFocusPoint(
            pixelX: sample.x,
            pixelY: sample.y,
            videoWidth: Double(sourceSize.width),
            videoHeight: Double(sourceSize.height)
        )
    }

    private nonisolated enum LoadedEventLogResult: Sendable {
        case loaded(RecordingEventLog)
        case missing
        case unreadable(String)
    }

    private nonisolated enum LoadedProjectResult: Sendable {
        case loaded(RecordingEditProject)
        case missing
        case unreadable(String)
    }

    private nonisolated struct LoadedAssets: Sendable {
        let videoTrackID: CMPersistentTrackID
        let naturalSize: CGSize
        let duration: CMTime
        let frameRate: Double
        let hasAudioTrack: Bool
        let eventLogResult: LoadedEventLogResult
        let savedProjectResult: LoadedProjectResult
    }

    @concurrent
    private static func loadAssetsOffMain(
        masterURL: URL,
        eventLogURL: URL,
        projectURL: URL
    ) async throws -> LoadedAssets {
        let fm = FileManager.default
        guard fm.fileExists(atPath: masterURL.path(percentEncoded: false)) else {
            throw RecordingExportError.masterFileMissing(masterURL)
        }

        let asset = AVURLAsset(url: masterURL)
        let info = try await RecordingVideoCompositionBuilder.loadVideoInfo(for: asset)
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []

        let eventLogResult: LoadedEventLogResult
        do {
            switch try RecordingExporter.loadEventLog(at: eventLogURL) {
            case let .loaded(log):
                eventLogResult = .loaded(log)
            case .missing:
                eventLogResult = .missing
            }
        } catch {
            eventLogResult = .unreadable(error.localizedDescription)
        }

        let savedProjectResult: LoadedProjectResult
        if fm.fileExists(atPath: projectURL.path(percentEncoded: false)) {
            do {
                let data = try Data(contentsOf: projectURL)
                let decoded = try RecordingEditProject.decodeJSON(data)
                savedProjectResult = .loaded(decoded)
            } catch let error as RecordingEditProjectError {
                savedProjectResult = .unreadable(error.localizedDescription)
            } catch {
                savedProjectResult = .unreadable("Saved edit project couldn’t be read (\(error.localizedDescription)).")
            }
        } else {
            savedProjectResult = .missing
        }

        return LoadedAssets(
            videoTrackID: info.track.trackID,
            naturalSize: info.naturalSize,
            duration: info.duration,
            frameRate: info.frameRate,
            hasAudioTrack: !audioTracks.isEmpty,
            eventLogResult: eventLogResult,
            savedProjectResult: savedProjectResult
        )
    }
}
