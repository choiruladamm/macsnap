import AVFoundation
import Foundation
import Observation
import OSLog
import Synchronization

/// Coordinates the full F8a screen recording lifecycle: source selection, countdown,
/// `SCStream` + `SCRecordingOutput` capture, event monitoring, elapsed timer, and `.events.json` export.
@Observable
final class RecordingCoordinator {
    static let shared = RecordingCoordinator()
    static let didFinishRecordingNotification = Notification.Name("com.choiruladamm.macsnap.didFinishRecording")

    private static let logger = Logger(subsystem: "com.choiruladamm.macsnap", category: "recording")
    private static let countdownDurationSeconds = 3

    struct EventMonitorHandle {
        let stop: () -> Void
        let isKeyTimingEnabled: () -> Bool
    }

    struct Dependencies {
        var hasScreenPermission: () -> Bool
        var requestScreenPermission: () -> Void
        var selectTarget: ((RecordingSourceMode) async throws -> RecordingSourceTarget?)?
        var recordSystemAudio: () -> Bool
        var recordMicrophone: () -> Bool
        var requestMicrophoneAccess: () async -> Bool
        var isCountdownEnabled: () -> Bool
        var recordingFrameRate: () -> RecordingFrameRate
        var showCaptureNotification: () -> Bool
        var prepareSaveFolder: () -> URL
        var makeSession: (
            _ target: RecordingSourceTarget,
            _ outputURL: URL,
            _ frameRate: RecordingFrameRate,
            _ captureSystemAudio: Bool,
            _ captureMicrophone: Bool,
            _ onUnexpectedFailure: @escaping @Sendable (Error) -> Void
        ) throws -> any RecordingSession
        var startEventMonitor: (
            _ mapper: RecordingCoordinateMapper,
            _ writer: RecordingEventLogWriter,
            _ target: RecordingSourceTarget
        ) -> EventMonitorHandle
        var postNotification: (_ title: String, _ body: String) -> Void
        var autoExportOnStop: () -> Bool = { false }
        var presentPostStop: (_ masterVideoURL: URL, _ eventLog: RecordingEventLog, _ autoStartExport: Bool) -> Void = { _, _, _ in }
        var cancelPostStopExports: () -> Void = {}
        var setStopRecordingHotkeyEnabled: (Bool) -> Void = { _ in }
        /// Settings → Recording → "Show recording controls".
        var showsRecordingControls: () -> Bool = { false }
        var showControls: (RecordingSourceTarget) -> Void = { _ in }
        var hideControls: () -> Void = {}
        /// Overrides `isCountdownEnabled` with an explicit duration (Off / 3 / 5 / 10 s).
        var countdownDuration: (() -> RecordingCountdownDuration)? = nil
        var isToolbarVisible: () -> Bool = { false }
        var showToolbar: (@escaping (RecordingSourceMode) -> Void) -> Void = { _ in }
        var hideToolbar: () -> Void = {}

        static var live: Dependencies {
            Dependencies(
                hasScreenPermission: { ScreenPermission.isGranted },
                requestScreenPermission: { ScreenPermission.requestIfNeeded() },
                selectTarget: nil,
                recordSystemAudio: { AppPreferences.recordSystemAudio },
                recordMicrophone: { AppPreferences.recordMicrophone },
                requestMicrophoneAccess: { await MicrophonePermission.requestAccessIfNeeded() },
                isCountdownEnabled: { AppPreferences.recordingCountdownEnabled },
                recordingFrameRate: { AppPreferences.recordingFrameRate },
                showCaptureNotification: { AppPreferences.showCaptureNotification },
                prepareSaveFolder: { SaveFolder.prepareForCapture() },
                makeSession: { target, outputURL, frameRate, captureSystemAudio, captureMicrophone, onUnexpectedFailure in
                    try ScreenRecordingSession(
                        target: target,
                        outputURL: outputURL,
                        frameRate: frameRate,
                        captureSystemAudio: captureSystemAudio,
                        captureMicrophone: captureMicrophone,
                        microphoneDeviceID: AppPreferences.recordMicrophoneDeviceID,
                        onUnexpectedFailure: onUnexpectedFailure
                    )
                },
                startEventMonitor: { mapper, writer, target in
                    let monitor = RecordingEventMonitor(
                        mapper: mapper,
                        writer: writer,
                        trackedWindowID: target.trackedWindowID,
                        displayBoundsCG: target.displayBoundsCG,
                        scaleFactor: target.scaleFactor
                    )
                    monitor.start()
                    return EventMonitorHandle(
                        stop: { monitor.stop() },
                        isKeyTimingEnabled: { monitor.keyTimingEnabled }
                    )
                },
                postNotification: { title, body in
                    Notifier.post(title, body: body)
                },
                autoExportOnStop: { AppPreferences.recordingAutoExportOnStop },
                presentPostStop: { masterVideoURL, eventLog, autoStartExport in
                    RecordingPostStopController.shared.present(
                        masterVideoURL: masterVideoURL,
                        eventLog: eventLog,
                        autoStartExport: autoStartExport
                    )
                },
                cancelPostStopExports: {
                    RecordingPostStopController.shared.cancelIfRunning()
                },
                showsRecordingControls: { AppPreferences.recordingShowControls },
                showControls: { target in
                    RecordingHUDController.shared.show(for: target)
                },
                hideControls: {
                    RecordingHUDController.shared.hide()
                },
                countdownDuration: { AppPreferences.recordingCountdownDuration },
                isToolbarVisible: { RecordingToolbarController.shared.isVisible },
                showToolbar: { onRecord in
                    RecordingToolbarController.shared.show(onRecord: onRecord)
                },
                hideToolbar: {
                    RecordingToolbarController.shared.hideImmediately()
                }
            )
        }
    }

    private(set) var state: RecordingState = .idle {
        didSet {
            if oldValue.acceptsStopHotkey != state.acceptsStopHotkey {
                updateStopRecordingHotkey()
            }
            if !(state.isStarting || state.isCapturing) {
                dismissControlsIfPresented()
            }
            if state.isIdle {
                currentTarget = nil
            }
        }
    }
    private(set) var elapsedSeconds = 0
    /// The floating controls were hidden by the user for this take; the menu bar or hotkey brings them back.
    private(set) var areControlsHidden = false
    /// True while a pause or resume is being applied to the capture session.
    private(set) var isPauseTransitioning = false
    /// URL of the `.mp4` currently being recorded or finalized, excluded from Library scans until complete.
    private(set) var activeRecordingURL: URL?

    @ObservationIgnored private let dependencies: Dependencies
    @ObservationIgnored private var stopRecordingHotkeyHandler: ((Bool) -> Void)?
    @ObservationIgnored private var areaOverlay: RecordingAreaOverlayController?
    @ObservationIgnored private var windowPicker: RecordingWindowPickerController?
    @ObservationIgnored private var countdownController: RecordingCountdownController?
    @ObservationIgnored private var activeSession: (any RecordingSession)?
    @ObservationIgnored private var activeContext: ActiveRecordingContext?
    @ObservationIgnored private var elapsedTimerTask: Task<Void, Never>?
    @ObservationIgnored private var nextAttemptID: UInt64 = 0
    @ObservationIgnored private var activeAttemptID: UInt64?
    @ObservationIgnored private var activeStartSessionTask: Task<Void, Error>?
    @ObservationIgnored private var isStartingSession = false
    @ObservationIgnored private var startCleanupWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var activeFinishTask: Task<Void, Never>?
    @ObservationIgnored private var pendingUnexpectedFailure: Error?
    @ObservationIgnored private var isTerminating = false
    /// Source of the take being started or recorded; reused by Restart.
    @ObservationIgnored private var currentTarget: RecordingSourceTarget?
    @ObservationIgnored private var areControlsPresented = false
    @ObservationIgnored private var pauseStartedHostTime: Double?
    /// Recorded time before the current run of the elapsed timer (paused time excluded).
    @ObservationIgnored private var elapsedBase: Duration = .zero
    @ObservationIgnored private var elapsedRunStartedAt: ContinuousClock.Instant?

    init(dependencies: Dependencies = .live) {
        self.dependencies = dependencies
    }

    func setStopRecordingHotkeyHandler(_ handler: @escaping (Bool) -> Void) {
        stopRecordingHotkeyHandler = handler
        handler(state.acceptsStopHotkey)
    }

    private func updateStopRecordingHotkey() {
        let enabled = state.acceptsStopHotkey
        dependencies.setStopRecordingHotkeyEnabled(enabled)
        stopRecordingHotkeyHandler?(enabled)
    }

    private struct ActiveRecordingContext {
        let attemptID: UInt64
        let videoURL: URL
        let target: RecordingSourceTarget
        let frameRate: RecordingFrameRate
        let audioMetadata: RecordingEventLog.AudioMetadata
        let eventWriter: RecordingEventLogWriter
        let eventMonitor: EventMonitorHandle
    }

    /// True when quitting the app must asynchronously finalize or tear down a live capture session.
    var needsAsyncTerminationCleanup: Bool {
        switch state {
        case .recording, .paused, .stopping:
            true
        case .starting:
            isStartingSession
        case .idle, .selecting, .countdown:
            false
        }
    }

    var formattedElapsedTime: String {
        Self.formatElapsedTime(seconds: elapsedSeconds)
    }

    nonisolated static func formatElapsedTime(seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped >= 3600 {
            return Duration.seconds(clamped).formatted(.time(pattern: .hourMinuteSecond(padHourToLength: 1)))
        }
        return Duration.seconds(clamped).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 1)))
    }

    func openToolbar() {
        guard state.isIdle else { return }
        dependencies.showToolbar { [weak self] mode in
            Task { await self?.start(mode) }
        }
    }

    func toggleToolbar() {
        if dependencies.isToolbarVisible() {
            dependencies.hideToolbar()
        } else {
            openToolbar()
        }
    }

    func start(_ mode: RecordingSourceMode) async {
        dependencies.hideToolbar()
        guard state.isIdle else {
            Self.logger.debug("Ignoring start(\(mode.rawValue, privacy: .public)) while state is active")
            return
        }

        guard dependencies.hasScreenPermission() else {
            dependencies.requestScreenPermission()
            return
        }

        let attemptID = beginAttempt()
        state = .selecting(mode)
        let target: RecordingSourceTarget?
        do {
            target = try await resolveTarget(for: mode)
        } catch {
            guard isAttemptActive(attemptID) else { return }
            clearAttemptIfActive(attemptID)
            state = .idle
            Self.logger.error("Failed to resolve recording source: \(error.localizedDescription, privacy: .public)")
            dependencies.postNotification("Recording couldn’t start", error.localizedDescription)
            return
        }

        guard isAttemptActive(attemptID), let target else {
            if isAttemptActive(attemptID) {
                clearAttemptIfActive(attemptID)
                state = .idle
            }
            return
        }

        await runAttempt(attemptID: attemptID, target: target)
    }

    /// Microphone check, countdown, then capture for an already chosen source.
    private func runAttempt(attemptID: UInt64, target: RecordingSourceTarget) async {
        let mode = target.mode
        state = .starting(mode)
        let captureSystemAudio = dependencies.recordSystemAudio()
        let microphoneRequested = dependencies.recordMicrophone()
        let captureMicrophone = await resolveMicrophoneCapture(requested: microphoneRequested, attemptID: attemptID)

        guard isAttemptActive(attemptID) else { return }

        let countdownSeconds = resolvedCountdownSeconds()
        if countdownSeconds > 0 {
            let countdown = RecordingCountdownController()
            countdownController = countdown
            let completed = await countdown.run(
                seconds: countdownSeconds,
                centeredIn: target.overlayAnchorRectAppKit
            ) { [weak self] remaining in
                guard let self, self.isAttemptActive(attemptID) else { return }
                self.state = .countdown(remaining: remaining, mode: mode)
            }
            if countdownController === countdown {
                countdownController = nil
            }
            guard completed, isAttemptActive(attemptID) else {
                if isAttemptActive(attemptID) {
                    clearAttemptIfActive(attemptID)
                    state = .idle
                }
                return
            }
        }

        guard isAttemptActive(attemptID) else { return }

        await beginRecording(
            attemptID: attemptID,
            target: target,
            captureSystemAudio: captureSystemAudio,
            microphoneRequested: microphoneRequested,
            captureMicrophone: captureMicrophone
        )
    }

    func stop() async {
        switch state {
        case .idle:
            return
        case .selecting:
            activeAttemptID = nil
            areaOverlay?.cancel()
            windowPicker?.cancel()
            state = .idle
        case .countdown:
            activeAttemptID = nil
            countdownController?.cancel()
            state = .idle
        case .starting:
            activeAttemptID = nil
            if isStartingSession {
                state = .stopping
                activeStartSessionTask?.cancel()
                await waitForStartCleanupIfNeeded()
            } else {
                state = .idle
            }
        case .recording, .paused:
            await finishActiveRecording(failureMessage: nil)
        case .stopping:
            if let activeFinishTask {
                await activeFinishTask.value
            } else if isStartingSession {
                await waitForStartCleanupIfNeeded()
            }
        }
    }

    func togglePause() async {
        if state.isPaused {
            await resume()
        } else {
            await pause()
        }
    }

    /// Stops writing frames and audio. The time until `resume()` leaves no gap in the file or event timeline.
    func pause() async {
        guard case let .recording(startedAt, mode) = state, !isPauseTransitioning,
              let session = activeSession, let context = activeContext else { return }
        isPauseTransitioning = true
        defer { isPauseTransitioning = false }
        pauseStartedHostTime = RecordingTimelineClock.currentHostTimeSeconds()
        freezeElapsedTimer()
        state = .paused(startedAt: startedAt, mode: mode)
        do {
            try await session.pause()
        } catch {
            guard activeContext?.attemptID == context.attemptID else { return }
            Self.logger.error("Pausing recording failed: \(error.localizedDescription, privacy: .public)")
            await finishActiveRecording(failureMessage: error.localizedDescription)
        }
    }

    func resume() async {
        guard case let .paused(startedAt, mode) = state, !isPauseTransitioning,
              let session = activeSession, let context = activeContext else { return }
        isPauseTransitioning = true
        defer { isPauseTransitioning = false }
        do {
            try await session.resume()
        } catch {
            guard activeContext?.attemptID == context.attemptID else { return }
            Self.logger.error("Resuming recording failed: \(error.localizedDescription, privacy: .public)")
            await finishActiveRecording(failureMessage: error.localizedDescription)
            return
        }
        // Stop or Discard may have ended the take while the session was resuming.
        guard activeContext?.attemptID == context.attemptID, state.isPaused else { return }
        if let pauseStartedHostTime {
            context.eventWriter.recordPause(
                fromHostTime: pauseStartedHostTime,
                toHostTime: RecordingTimelineClock.currentHostTimeSeconds()
            )
        }
        pauseStartedHostTime = nil
        state = .recording(startedAt: startedAt, mode: mode)
        startElapsedTimer()
    }

    /// Stops and deletes the take (video and sidecars) without showing the post-stop card.
    func discard() async {
        switch state {
        case .recording, .paused:
            await finishActiveRecording(failureMessage: nil, discardTake: true)
        case .selecting, .countdown, .starting:
            await stop()
        case .idle, .stopping:
            return
        }
    }

    /// Throws the current take away and starts a new one from the same source, without the picker.
    func restart() async {
        guard state.isStarting || state.isCapturing, let target = currentTarget else { return }
        await discard()
        guard state.isIdle else { return }
        let attemptID = beginAttempt()
        await runAttempt(attemptID: attemptID, target: target)
    }

    func toggleControls() {
        if areControlsHidden {
            showControls()
        } else {
            hideControls()
        }
    }

    /// Hides the floating controls for the rest of this take; recording continues.
    func hideControls() {
        guard currentTarget != nil, state.isStarting || state.isCapturing else { return }
        areControlsHidden = true
        dismissControlsIfPresented()
    }

    func showControls() {
        guard currentTarget != nil, state.isStarting || state.isCapturing else { return }
        areControlsHidden = false
        presentControlsIfNeeded()
    }

    private func presentControlsIfNeeded() {
        guard !areControlsPresented, !areControlsHidden, dependencies.showsRecordingControls(),
              let target = currentTarget else { return }
        // Only show controls when the capture filter keeps MacSnap's own windows out of the video.
        guard target.excludesOwnApplication else {
            Self.logger.error("Recording controls not shown: capture filter does not exclude MacSnap")
            return
        }
        areControlsPresented = true
        dependencies.showControls(target)
    }

    private func dismissControlsIfPresented() {
        guard areControlsPresented else { return }
        areControlsPresented = false
        dependencies.hideControls()
    }

    /// Gracefully finishes an active recording (or tears down an in-progress start) before app exit,
    /// bounded by `timeout` so termination never hangs if capture finalization stalls.
    func finishForTermination(timeout: Duration = .seconds(5)) async {
        isTerminating = true
        guard needsAsyncTerminationCleanup else {
            stopImmediatelyForTermination()
            return
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let pending = Mutex<CheckedContinuation<Void, Never>?>(continuation)
            let resumeOnce: @Sendable () -> Void = {
                pending.withLock { slot in
                    let cont = slot
                    slot = nil
                    return cont
                }?.resume()
            }

            let timeoutTask = Task { @concurrent in
                try? await Task.sleep(for: timeout)
                resumeOnce()
            }

            Task {
                await self.stop()
                timeoutTask.cancel()
                resumeOnce()
            }
        }
    }

    func stopImmediatelyForTermination() {
        dependencies.hideToolbar()
        activeAttemptID = nil
        pendingUnexpectedFailure = nil
        areaOverlay?.cancel()
        windowPicker?.cancel()
        countdownController?.cancel()
        dependencies.cancelPostStopExports()
        activeStartSessionTask?.cancel()
        activeStartSessionTask = nil
        elapsedTimerTask?.cancel()
        elapsedTimerTask = nil
        activeContext?.eventMonitor.stop()
        activeContext = nil
        activeSession = nil
        activeRecordingURL = nil
        isStartingSession = false
        resumeStartCleanupWaiters()
        pauseStartedHostTime = nil
        elapsedBase = .zero
        elapsedRunStartedAt = nil
        state = .idle
        elapsedSeconds = 0
    }

    private func resolvedCountdownSeconds() -> Int {
        if let durationProvider = dependencies.countdownDuration {
            durationProvider().seconds
        } else {
            dependencies.isCountdownEnabled() ? Self.countdownDurationSeconds : 0
        }
    }

    private func beginAttempt() -> UInt64 {
        nextAttemptID &+= 1
        activeAttemptID = nextAttemptID
        pendingUnexpectedFailure = nil
        areControlsHidden = false
        return nextAttemptID
    }

    private func isAttemptActive(_ attemptID: UInt64) -> Bool {
        activeAttemptID == attemptID
    }

    private func clearAttemptIfActive(_ attemptID: UInt64) {
        if activeAttemptID == attemptID {
            activeAttemptID = nil
        }
    }

    private func clearActiveRecordingURLIfMatching(_ url: URL) {
        if activeRecordingURL == url {
            activeRecordingURL = nil
        }
    }

    private func waitForStartCleanupIfNeeded() async {
        guard isStartingSession else { return }
        await withCheckedContinuation { continuation in
            startCleanupWaiters.append(continuation)
        }
    }

    private func resumeStartCleanupWaiters() {
        let waiters = startCleanupWaiters
        startCleanupWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func resolveTarget(for mode: RecordingSourceMode) async throws -> RecordingSourceTarget? {
        if let customSelect = dependencies.selectTarget {
            return try await customSelect(mode)
        }
        return try await selectTarget(for: mode)
    }

    private func selectTarget(for mode: RecordingSourceMode) async throws -> RecordingSourceTarget? {
        switch mode {
        case .screen:
            return try await RecordingSourceResolver.resolveScreenTarget()
        case .area:
            let overlay = RecordingAreaOverlayController()
            areaOverlay = overlay
            let selection = await overlay.selectArea()
            if areaOverlay === overlay {
                areaOverlay = nil
            }
            guard let selection else { return nil }
            return try await RecordingSourceResolver.resolveAreaTarget(
                areaAppKit: selection.rectAppKit,
                on: selection.screen
            )
        case .window:
            let windows = try await RecordingSourceResolver.selectableWindows()
            guard !windows.isEmpty else {
                throw RecordingSourceError.windowNoLongerAvailable
            }
            let primaryHeight = RecordingSourceResolver.primaryDisplayHeight()
            let picker = RecordingWindowPickerController()
            windowPicker = picker
            let selectedWindowID = await picker.selectWindow(from: windows, primaryDisplayHeight: primaryHeight)
            if windowPicker === picker {
                windowPicker = nil
            }
            guard let selectedWindowID else { return nil }
            return try await RecordingSourceResolver.resolveWindowTarget(windowID: selectedWindowID)
        }
    }

    private func resolveMicrophoneCapture(requested: Bool, attemptID: UInt64) async -> Bool {
        guard requested else { return false }
        let granted = await dependencies.requestMicrophoneAccess()
        if !granted, isAttemptActive(attemptID) {
            dependencies.postNotification(
                "Recording without microphone",
                "Microphone permission is off. Enable MacSnap in System Settings → Privacy & Security → Microphone."
            )
        }
        return granted
    }

    private func beginRecording(
        attemptID: UInt64,
        target: RecordingSourceTarget,
        captureSystemAudio: Bool,
        microphoneRequested: Bool,
        captureMicrophone: Bool
    ) async {
        guard isAttemptActive(attemptID) else { return }
        state = .starting(target.mode)
        currentTarget = target
        presentControlsIfNeeded()

        let folderURL = dependencies.prepareSaveFolder()
        let videoURL = RecordingFileNaming.uniqueVideoURL(in: folderURL, for: .now)
        let frameRate = dependencies.recordingFrameRate()
        let audioMetadata = RecordingEventLog.AudioMetadata(
            systemAudioCaptured: captureSystemAudio,
            microphoneRequested: microphoneRequested,
            microphoneCaptured: captureMicrophone
        )

        let mapper = RecordingCoordinateMapper(
            primaryDisplayHeight: target.primaryDisplayHeight,
            sourceFrameCG: target.initialSourceFrameCG,
            videoWidth: target.videoWidth,
            videoHeight: target.videoHeight
        )
        let eventWriter = RecordingEventLogWriter()

        activeRecordingURL = videoURL
        isStartingSession = true
        var eventMonitor: EventMonitorHandle?
        var createdSession: (any RecordingSession)?

        defer {
            isStartingSession = false
            resumeStartCleanupWaiters()
        }

        do {
            let session = try dependencies.makeSession(
                target,
                videoURL,
                frameRate,
                captureSystemAudio,
                captureMicrophone
            ) { [weak self] error in
                Task { @MainActor in
                    await self?.handleUnexpectedStreamFailure(error, attemptID: attemptID)
                }
            }
            createdSession = session

            let monitor = dependencies.startEventMonitor(mapper, eventWriter, target)
            eventMonitor = monitor

            let startTask = Task {
                try await session.start()
            }
            activeStartSessionTask = startTask
            try await startTask.value
            activeStartSessionTask = nil

            guard isAttemptActive(attemptID) else {
                monitor.stop()
                _ = await session.stop()
                try? FileManager.default.removeItem(at: videoURL)
                clearActiveRecordingURLIfMatching(videoURL)
                if activeAttemptID == nil {
                    elapsedSeconds = 0
                    state = .idle
                }
                return
            }

            activeSession = session
            activeContext = ActiveRecordingContext(
                attemptID: attemptID,
                videoURL: videoURL,
                target: target,
                frameRate: frameRate,
                audioMetadata: audioMetadata,
                eventWriter: eventWriter,
                eventMonitor: monitor
            )
            elapsedSeconds = 0
            elapsedBase = .zero
            pauseStartedHostTime = nil
            state = .recording(startedAt: .now, mode: target.mode)
            startElapsedTimer()

            if let pendingError = pendingUnexpectedFailure {
                pendingUnexpectedFailure = nil
                isStartingSession = false
                resumeStartCleanupWaiters()
                await finishActiveRecording(failureMessage: pendingError.localizedDescription)
            }
        } catch {
            activeStartSessionTask = nil
            eventMonitor?.stop()
            if let createdSession {
                _ = await createdSession.stop()
            }
            try? FileManager.default.removeItem(at: videoURL)
            clearActiveRecordingURLIfMatching(videoURL)

            let wasCancelledByStop = !isAttemptActive(attemptID)
            clearAttemptIfActive(attemptID)
            if activeAttemptID == nil {
                elapsedSeconds = 0
                state = .idle
            }

            if !wasCancelledByStop {
                Self.logger.error("Failed to start screen recording: \(error.localizedDescription, privacy: .public)")
                dependencies.postNotification("Recording couldn’t start", error.localizedDescription)
            }
        }
    }

    private func handleUnexpectedStreamFailure(_ error: Error, attemptID: UInt64) async {
        guard isAttemptActive(attemptID) else { return }
        if state.isStarting {
            pendingUnexpectedFailure = error
            return
        }
        guard state.isCapturing else { return }
        Self.logger.error("Screen recording interrupted: \(error.localizedDescription, privacy: .public)")
        await finishActiveRecording(failureMessage: error.localizedDescription)
    }

    private func finishActiveRecording(failureMessage: String?, discardTake: Bool = false) async {
        if let existingFinishTask = activeFinishTask {
            await existingFinishTask.value
            return
        }

        guard let session = activeSession, let context = activeContext else {
            activeAttemptID = nil
            activeRecordingURL = nil
            state = .idle
            elapsedSeconds = 0
            return
        }

        let finishTask = Task {
            if discardTake {
                await performDiscard(session: session, context: context)
            } else {
                await performFinish(session: session, context: context, failureMessage: failureMessage)
            }
        }
        activeFinishTask = finishTask
        await finishTask.value
        if activeFinishTask == finishTask {
            activeFinishTask = nil
        }
    }

    /// Shared first step of Stop and Discard: leave the capturing state and stop input monitoring.
    private func beginEndingTake(_ context: ActiveRecordingContext) {
        state = .stopping
        activeSession = nil
        activeContext = nil
        clearAttemptIfActive(context.attemptID)
        elapsedTimerTask?.cancel()
        elapsedTimerTask = nil
        elapsedRunStartedAt = nil
        elapsedBase = .zero
        context.eventMonitor.stop()
    }

    private func performDiscard(session: any RecordingSession, context: ActiveRecordingContext) async {
        beginEndingTake(context)
        pauseStartedHostTime = nil
        await session.discard()
        let fileManager = FileManager.default
        for url in [context.videoURL] + RecordingFileNaming.allSidecarURLs(for: context.videoURL) {
            try? fileManager.removeItem(at: url)
        }
        clearActiveRecordingURLIfMatching(context.videoURL)
        elapsedSeconds = 0
        state = .idle
    }

    private func performFinish(
        session: any RecordingSession,
        context: ActiveRecordingContext,
        failureMessage: String?
    ) async {
        beginEndingTake(context)

        let stopHostTime = RecordingTimelineClock.currentHostTimeSeconds()
        if let pauseStartedHostTime {
            context.eventWriter.recordPause(fromHostTime: pauseStartedHostTime, toHostTime: stopHostTime)
        }
        pauseStartedHostTime = nil
        let stopResult = await session.stop()
        let sessionTiming = stopResult.timing
        var stopErrorMessage = failureMessage
        if let error = stopResult.error {
            Self.logger.error("Error stopping recording session: \(error.localizedDescription, privacy: .public)")
            if stopErrorMessage == nil {
                stopErrorMessage = error.localizedDescription
            }
        }

        let videoSize = (try? context.videoURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let videoExists = FileManager.default.fileExists(atPath: context.videoURL.path(percentEncoded: false)) && videoSize > 0
        if videoExists {
            RecordingFileNaming.applyStandardFilePermissions(to: context.videoURL)

            if let fallback = sessionTiming.fallbackStartHostTime {
                context.eventWriter.setFallbackStart(hostTime: fallback)
            }
            if let firstPTS = sessionTiming.firstVideoFramePTS {
                context.eventWriter.recordVideoFrame(ptsSeconds: firstPTS)
            }
            if !sessionTiming.segments.isEmpty {
                // Exact per-part placement in the joined file; overrides the wall-clock pause spans.
                context.eventWriter.setSegments(sessionTiming.segments)
            }
            if let lastPTS = sessionTiming.lastVideoFramePTS {
                context.eventWriter.recordVideoFrame(ptsSeconds: lastPTS)
            }

            let assetDuration = await Self.loadAssetDuration(at: context.videoURL)
            let finalDuration = assetDuration ?? sessionTiming.recordedDuration
            let log = context.eventWriter.buildLog(
                createdAt: .now,
                videoFileName: context.videoURL.lastPathComponent,
                source: context.target.sourceMetadata,
                videoWidth: context.target.videoWidth,
                videoHeight: context.target.videoHeight,
                targetFrameRate: context.frameRate.rawValue,
                scaleFactor: context.target.scaleFactor,
                audio: context.audioMetadata,
                keyTimingEnabled: context.eventMonitor.isKeyTimingEnabled(),
                encodedDuration: finalDuration,
                stopHostTime: stopHostTime
            )

            let sidecarURL = RecordingFileNaming.eventsSidecarURL(for: context.videoURL)
            do {
                try await Self.writeEventLog(log, to: sidecarURL)
            } catch {
                Self.logger.error("Failed to write event log sidecar: \(error.localizedDescription, privacy: .public)")
            }

            clearActiveRecordingURLIfMatching(context.videoURL)
            NotificationCenter.default.post(name: Self.didFinishRecordingNotification, object: context.videoURL)

            if let stopErrorMessage {
                dependencies.postNotification("Recording stopped early", "\(stopErrorMessage) · Saved \(context.videoURL.lastPathComponent)")
            } else if dependencies.showCaptureNotification() {
                let folderDisplayPath = SaveFolder.displayPath(for: context.videoURL.deletingLastPathComponent())
                dependencies.postNotification("Recording saved", "\(context.videoURL.lastPathComponent) · \(folderDisplayPath)")
            }

            if !isTerminating {
                dependencies.presentPostStop(
                    context.videoURL,
                    log,
                    dependencies.autoExportOnStop()
                )
            }
        } else {
            clearActiveRecordingURLIfMatching(context.videoURL)
            if let stopErrorMessage {
                dependencies.postNotification("Recording failed", stopErrorMessage)
            }
        }

        elapsedSeconds = 0
        state = .idle
    }

    /// Ticks `elapsedSeconds` on whole seconds of recorded time, continuing from `elapsedBase` after a pause.
    private func startElapsedTimer() {
        elapsedTimerTask?.cancel()
        let clock = ContinuousClock()
        let runStart = clock.now
        let base = elapsedBase
        elapsedRunStartedAt = runStart
        elapsedTimerTask = Task { [weak self] in
            var nextSecond = Int((base / .seconds(1)).rounded(.down)) + 1

            while !Task.isCancelled {
                do {
                    try await clock.sleep(until: runStart + (.seconds(nextSecond) - base))
                } catch {
                    break
                }
                guard let self, self.state.isRecording else { break }
                self.elapsedSeconds = nextSecond
                nextSecond += 1
            }
        }
    }

    private func freezeElapsedTimer() {
        if let elapsedRunStartedAt {
            elapsedBase += ContinuousClock.now - elapsedRunStartedAt
        }
        elapsedRunStartedAt = nil
        elapsedTimerTask?.cancel()
        elapsedTimerTask = nil
    }

    @concurrent
    private static func loadAssetDuration(at url: URL) async -> Double? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration),
              duration.isValid,
              !duration.isIndefinite,
              duration.seconds.isFinite,
              duration.seconds > 0 else {
            return nil
        }
        return duration.seconds
    }

    @concurrent
    private static func writeEventLog(_ log: RecordingEventLog, to url: URL) async throws {
        try RecordingEventLogWriter.write(log, to: url)
    }
}
