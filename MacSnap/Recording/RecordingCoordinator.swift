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
        var countdownDuration: () -> RecordingCountdownDuration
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
        /// Settings → Recording → "Show recording HUD".
        var showsRecordingControls: () -> Bool = { false }
        var showControls: (RecordingSourceTarget) -> Void = { _ in }
        var hideControls: () -> Void = {}
        var isToolbarVisible: () -> Bool = { false }
        var showToolbar: (@escaping (RecordingSourceMode) -> Void) -> Void = { _ in }
        var hideToolbar: () -> Void = {}
        var captureFilterOptions: () -> RecordingCaptureFilterOptions = { AppPreferences.recordingCaptureFilterOptions }
        var showAreaBorder: (RecordingSourceTarget) -> Void = { _ in }
        var beginAreaBorderDimming: () -> Void = {}
        var hideAreaBorder: () -> Void = {}
        var availableDiskSpaceBytes: @Sendable (URL) -> Int64? = { _ in nil }
        var probeSaveFolderURL: (() -> URL)? = nil
        var diskSpacePollInterval: Duration = RecordingDiskSpacePolicy.recordingPollInterval
        var availableMicrophones: () -> [RecordingAudioInputDevice] = { [] }
        var selectedMicrophoneDeviceID: () -> String? = { nil }
        var setSelectedMicrophoneDeviceID: (String?) -> Void = { _ in }
        var isMicrophoneMuted: (String?) -> Bool = { _ in false }
        var startMicrophoneLevelMonitoring: (_ deviceID: String?, _ onLevel: @escaping (Double) -> Void) -> (() -> Void) = { _, _ in {} }
        var makeCountdown: () -> any RecordingCountdownRunning = { RecordingCountdownController() }

        static var live: Dependencies {
            Dependencies(
                hasScreenPermission: { ScreenPermission.isGranted },
                requestScreenPermission: { ScreenPermission.requestIfNeeded() },
                selectTarget: nil,
                recordSystemAudio: { AppPreferences.recordSystemAudio },
                recordMicrophone: { AppPreferences.recordMicrophone },
                requestMicrophoneAccess: { await MicrophonePermission.requestAccessIfNeeded() },
                countdownDuration: { AppPreferences.recordingCountdownDuration },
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
                        scaleFactor: target.scaleFactor,
                        recordShortcuts: AppPreferences.recordingShowKeyboardShortcuts,
                        // Re-checked per recording, never prompts (#130).
                        accessibilityQueries: AccessibilityPermission.isGranted ? RecordingAccessibilityQuery.live : nil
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
                isToolbarVisible: { RecordingToolbarController.shared.isVisible },
                showToolbar: { onRecord in
                    RecordingToolbarController.shared.show(onRecord: onRecord)
                },
                hideToolbar: {
                    RecordingToolbarController.shared.hideImmediately()
                },
                captureFilterOptions: { AppPreferences.recordingCaptureFilterOptions },
                showAreaBorder: { target in
                    RecordingAreaBorderController.shared.show(for: target)
                },
                beginAreaBorderDimming: {
                    RecordingAreaBorderController.shared.beginDimmingCountdown()
                },
                hideAreaBorder: {
                    RecordingAreaBorderController.shared.hide()
                },
                availableDiskSpaceBytes: { folderURL in
                    RecordingDiskSpacePolicy.availableCapacityBytes(for: folderURL)
                },
                probeSaveFolderURL: { SaveFolder.url },
                diskSpacePollInterval: RecordingDiskSpacePolicy.recordingPollInterval,
                availableMicrophones: {
                    RecordingAudioInputDevice.availableDevices()
                },
                selectedMicrophoneDeviceID: {
                    AppPreferences.recordMicrophoneDeviceID
                },
                setSelectedMicrophoneDeviceID: { deviceID in
                    AppPreferences.setRecordMicrophoneDeviceID(deviceID)
                },
                isMicrophoneMuted: { deviceID in
                    RecordingAudioInputDevice.isDeviceMuted(uniqueID: deviceID)
                },
                startMicrophoneLevelMonitoring: { deviceID, onLevel in
                    let meter = RecordingMicLevelMeter()
                    meter.onLevelSample = onLevel
                    meter.update(isEnabled: true, deviceID: deviceID, isAuthorized: true)
                    return {
                        meter.onLevelSample = nil
                        meter.stop()
                    }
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
                dismissAreaBorderIfPresented()
            }
            if state.isIdle {
                currentTarget = nil
                diskSpaceStatus = .sufficient
                seenWarningKindsForTake = []
                dismissedWarningKindsForTake = []
                lastObservedWarningKinds = []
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
    /// Live save-volume disk space status shown on the HUD while recording.
    private(set) var diskSpaceStatus: RecordingDiskSpaceStatus = .sufficient
    /// True when the active microphone has been silent for 5 s, muted, or disconnected mid-recording.
    private(set) var showsMicrophoneWarning = false
    /// Connected audio input devices exposed to the HUD's microphone switcher.
    private(set) var availableMicrophones: [RecordingAudioInputDevice] = []
    /// Currently selected microphone device ID (`nil` means System Default).
    private(set) var selectedMicrophoneDeviceID: String?

    @ObservationIgnored private let dependencies: Dependencies
    @ObservationIgnored private var stopRecordingHotkeyHandler: ((Bool) -> Void)?
    @ObservationIgnored private var areaOverlay: RecordingAreaOverlayController?
    @ObservationIgnored private var windowPicker: RecordingWindowPickerController?
    @ObservationIgnored private var countdownController: (any RecordingCountdownRunning)?
    @ObservationIgnored private var activeSession: (any RecordingSession)?
    @ObservationIgnored private var activeContext: ActiveRecordingContext?
    @ObservationIgnored private var elapsedTimerTask: Task<Void, Never>?
    @ObservationIgnored private var diskSpaceMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var micDeviceObserverTask: Task<Void, Never>?
    @ObservationIgnored private var stopMicLevelMonitoring: (() -> Void)?
    @ObservationIgnored private var micWarningState = RecordingMicWarningState()
    @ObservationIgnored private var seenWarningKindsForTake: RecordingHUDWarningKinds = []
    @ObservationIgnored private var dismissedWarningKindsForTake: RecordingHUDWarningKinds = []
    @ObservationIgnored private var lastObservedWarningKinds: RecordingHUDWarningKinds = []
    @ObservationIgnored private var lastMuteCheckTimestamp = -Double.infinity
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
    @ObservationIgnored private var isAreaBorderPresented = false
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

        let probeURL = dependencies.probeSaveFolderURL?() ?? dependencies.prepareSaveFolder()
        let preStartDiskSpace = RecordingDiskSpacePolicy.evaluate(
            availableBytes: dependencies.availableDiskSpaceBytes(probeURL)
        )
        if preStartDiskSpace.shouldStopRecording {
            notifyNotEnoughDiskSpace(status: preStartDiskSpace)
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

        let countdownSeconds = dependencies.countdownDuration().seconds
        var prewarmed: PrewarmedSession?
        if countdownSeconds > 0 {
            // Start capture (and the mic) with the countdown so the take starts when it ends: a cold
            // microphone otherwise delayed the first mic recording after launch by ~2 s.
            prewarmed = prewarmSession(
                attemptID: attemptID,
                target: target,
                captureSystemAudio: captureSystemAudio,
                captureMicrophone: captureMicrophone
            )
            let countdown = dependencies.makeCountdown()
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
                // Back to idle first so the menu, HUD and the next start() see it at once; the warm-up
                // stops in the background.
                if isAttemptActive(attemptID) {
                    clearAttemptIfActive(attemptID)
                    state = .idle
                }
                discardPrewarmedInBackground(prewarmed)
                return
            }
        }

        guard isAttemptActive(attemptID) else {
            discardPrewarmedInBackground(prewarmed)
            return
        }

        await beginRecording(
            attemptID: attemptID,
            target: target,
            captureSystemAudio: captureSystemAudio,
            microphoneRequested: microphoneRequested,
            captureMicrophone: captureMicrophone,
            prewarmed: prewarmed
        )
    }

    /// A session whose stream was started during the countdown; `beginRecording` attaches its file.
    private struct PrewarmedSession {
        let session: any RecordingSession
        let frameRate: RecordingFrameRate
    }

    private func prewarmSession(
        attemptID: UInt64,
        target: RecordingSourceTarget,
        captureSystemAudio: Bool,
        captureMicrophone: Bool
    ) -> PrewarmedSession? {
        let folderURL = dependencies.prepareSaveFolder()
        // Placeholder: nothing is written during the warm-up, and beginRecording renames it to the real start time.
        let videoURL = RecordingFileNaming.uniqueVideoURL(in: folderURL, for: .now)
        let frameRate = dependencies.recordingFrameRate()
        // If this throws, beginRecording makes a fresh session after the countdown and reports the error.
        guard let session = try? dependencies.makeSession(
            target,
            videoURL,
            frameRate,
            captureSystemAudio,
            captureMicrophone,
            { [weak self] error in
                Task { @MainActor in
                    await self?.handleUnexpectedStreamFailure(error, attemptID: attemptID)
                }
            }
        ) else { return nil }
        session.prepare()
        return PrewarmedSession(session: session, frameRate: frameRate)
    }

    /// Stops a warm-up that never became a take (countdown cancelled, attempt replaced, or no disk space).
    /// Runs detached from the coordinator's state, which is already idle; no file was written.
    private func discardPrewarmedInBackground(_ prewarmed: PrewarmedSession?) {
        guard let session = prewarmed?.session else { return }
        Task { await session.discard() }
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
        micWarningState.pause()
        syncMicrophoneWarningVisibility()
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
        micWarningState.resume()
        syncMicrophoneWarningVisibility()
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
        dismissedWarningKindsForTake.formUnion(seenWarningKindsForTake.union(activeWarningKinds))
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

    private func presentAreaBorderIfNeeded() {
        guard !isAreaBorderPresented,
              let target = currentTarget,
              target.mode == .area,
              target.excludesOwnApplication else {
            return
        }
        isAreaBorderPresented = true
        dependencies.showAreaBorder(target)
    }

    private func dismissAreaBorderIfPresented() {
        guard isAreaBorderPresented else { return }
        isAreaBorderPresented = false
        dependencies.hideAreaBorder()
    }

    /// Switches the active microphone mid-recording from the HUD warning without stopping the take.
    func selectMicrophoneDevice(_ deviceID: String?) async {
        dependencies.setSelectedMicrophoneDeviceID(deviceID)
        availableMicrophones = dependencies.availableMicrophones()
        selectedMicrophoneDeviceID = RecordingAudioInputDevice.resolvedDeviceID(
            savedID: deviceID,
            availableIDs: availableMicrophones.map(\.id)
        )
        let effectiveID = RecordingAudioInputDevice.effectiveDeviceID(
            savedID: selectedMicrophoneDeviceID,
            devices: availableMicrophones
        )
        micWarningState.selectDevice(effectiveID)
        lastMuteCheckTimestamp = -Double.infinity
        syncMicrophoneWarningVisibility()

        guard state.isCapturing, activeContext?.audioMetadata.microphoneCaptured == true else { return }
        restartMicrophoneLevelMonitor(deviceID: selectedMicrophoneDeviceID)
        if let session = activeSession {
            do {
                try await session.switchMicrophone(deviceID: selectedMicrophoneDeviceID)
            } catch {
                Self.logger.error("Switching recording microphone failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Feeds one live microphone amplitude sample into the silence/mute warning tracker.
    func handleMicrophoneLevelSample(
        _ level: Double,
        at timestamp: Double = RecordingTimelineClock.currentHostTimeSeconds()
    ) {
        guard state.isRecording, micWarningState.isMonitoring else { return }
        micWarningState.ingestLevel(level, at: timestamp)
        if timestamp - lastMuteCheckTimestamp >= 1.0 {
            lastMuteCheckTimestamp = timestamp
            let muted = dependencies.isMicrophoneMuted(micWarningState.activeDeviceID)
            micWarningState.handleMuteChanged(isMuted: muted)
        }
        syncMicrophoneWarningVisibility()
    }

    /// Processes live audio device connect/disconnect events during recording without stopping the take.
    func handleMicrophoneDeviceListChanged(disconnectedDeviceID: String? = nil) {
        availableMicrophones = dependencies.availableMicrophones()
        selectedMicrophoneDeviceID = RecordingAudioInputDevice.resolvedDeviceID(
            savedID: dependencies.selectedMicrophoneDeviceID(),
            availableIDs: availableMicrophones.map(\.id)
        )
        guard micWarningState.isMonitoring else { return }
        micWarningState.handleDeviceListChanged(
            availableDeviceIDs: availableMicrophones.map(\.id),
            disconnectedDeviceID: disconnectedDeviceID
        )
        if !micWarningState.isDisconnected {
            let muted = dependencies.isMicrophoneMuted(micWarningState.activeDeviceID)
            micWarningState.handleMuteChanged(isMuted: muted)
        }
        syncMicrophoneWarningVisibility()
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
        stopDiskSpaceMonitor()
        stopMicrophoneMonitoring()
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

    private func beginAttempt() -> UInt64 {
        nextAttemptID &+= 1
        activeAttemptID = nextAttemptID
        pendingUnexpectedFailure = nil
        areControlsHidden = false
        seenWarningKindsForTake = []
        dismissedWarningKindsForTake = []
        lastObservedWarningKinds = []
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
        let filterOptions = dependencies.captureFilterOptions()
        switch mode {
        case .screen:
            return try await RecordingSourceResolver.resolveScreenTarget(options: filterOptions)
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
                on: selection.screen,
                options: filterOptions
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
        captureMicrophone: Bool,
        prewarmed: PrewarmedSession? = nil
    ) async {
        guard isAttemptActive(attemptID) else {
            discardPrewarmedInBackground(prewarmed)
            return
        }
        let startRequestedAt = ContinuousClock.now
        state = .starting(target.mode)
        currentTarget = target

        let folderURL = dependencies.prepareSaveFolder()
        let initialDiskSpace = RecordingDiskSpacePolicy.evaluate(
            availableBytes: dependencies.availableDiskSpaceBytes(folderURL)
        )
        if initialDiskSpace.shouldStopRecording {
            discardPrewarmedInBackground(prewarmed)
            clearAttemptIfActive(attemptID)
            elapsedSeconds = 0
            state = .idle
            notifyNotEnoughDiskSpace(status: initialDiskSpace)
            return
        }
        diskSpaceStatus = initialDiskSpace
        let initialWarnings = activeWarningKinds
        lastObservedWarningKinds = initialWarnings
        seenWarningKindsForTake.formUnion(initialWarnings)
        presentControlsIfNeeded()
        presentAreaBorderIfNeeded()

        // Named for when the take starts (the countdown's end), also for a session warmed up during it.
        let videoURL = RecordingFileNaming.uniqueVideoURL(in: folderURL, for: .now)
        prewarmed?.session.setOutputURL(videoURL)
        let frameRate = prewarmed?.frameRate ?? dependencies.recordingFrameRate()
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
            let session = try prewarmed?.session ?? dependencies.makeSession(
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
            // Timing log for the mic cold-start fix (#104): countdown end → the output really started writing
            // (start() waits for it; the session also logs the output start and first frame times).
            let startDelay = startRequestedAt.duration(to: .now)
            Self.logger.info("Capture live \(startDelay.formatted(.units(allowed: [.milliseconds])), privacy: .public) after start request (prewarmed: \(prewarmed != nil, privacy: .public), mic: \(captureMicrophone, privacy: .public))")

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
            if isAreaBorderPresented {
                dependencies.beginAreaBorderDimming()
            }
            startDiskSpaceMonitor(for: folderURL, attemptID: attemptID)
            if captureMicrophone {
                startMicrophoneMonitoring()
            }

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

    private struct StopNotice {
        let title: String
        let bodyPrefix: String
    }

    private func finishActiveRecording(
        failureMessage: String?,
        discardTake: Bool = false,
        stopNotice: StopNotice? = nil
    ) async {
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
                await performFinish(
                    session: session,
                    context: context,
                    failureMessage: failureMessage,
                    stopNotice: stopNotice
                )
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
        stopDiskSpaceMonitor()
        stopMicrophoneMonitoring()
        seenWarningKindsForTake = []
        dismissedWarningKindsForTake = []
        lastObservedWarningKinds = []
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
        failureMessage: String?,
        stopNotice: StopNotice? = nil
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

            if let stopNotice {
                dependencies.postNotification(
                    stopNotice.title,
                    "\(stopNotice.bodyPrefix) Saved \(context.videoURL.lastPathComponent)."
                )
            } else if let stopErrorMessage {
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
            if let stopNotice {
                dependencies.postNotification(stopNotice.title, stopNotice.bodyPrefix)
            } else if let stopErrorMessage {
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

    private func startDiskSpaceMonitor(for folderURL: URL, attemptID: UInt64) {
        diskSpaceMonitorTask?.cancel()
        let pollInterval = dependencies.diskSpacePollInterval
        let probe = dependencies.availableDiskSpaceBytes
        diskSpaceMonitorTask = Task { @concurrent [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: pollInterval)
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                let available = probe(folderURL)
                let status = RecordingDiskSpacePolicy.evaluate(availableBytes: available)
                let shouldContinue = await MainActor.run { [weak self] () -> Bool in
                    guard let self,
                          self.isAttemptActive(attemptID),
                          self.state.isCapturing else {
                        return false
                    }
                    self.diskSpaceStatus = status
                    self.syncWarningVisibilityAndHUD()
                    if status.shouldStopRecording {
                        Task { await self.handleCriticalDiskSpace(status: status, attemptID: attemptID) }
                        return false
                    }
                    return true
                }
                if !shouldContinue { break }
            }
        }
    }

    private func stopDiskSpaceMonitor() {
        diskSpaceMonitorTask?.cancel()
        diskSpaceMonitorTask = nil
    }

    private func handleCriticalDiskSpace(status: RecordingDiskSpaceStatus, attemptID: UInt64) async {
        guard isAttemptActive(attemptID), state.isCapturing else { return }
        let bodyPrefix: String = if let formatted = status.formattedAvailableSpace {
            "Free space dropped below 500 MB (\(formatted) available)."
        } else {
            "Free space dropped below 500 MB."
        }
        Self.logger.error("Stopping recording safely due to low disk space: \(bodyPrefix, privacy: .public)")
        await finishActiveRecording(
            failureMessage: nil,
            stopNotice: StopNotice(title: "Recording stopped — low disk space", bodyPrefix: bodyPrefix)
        )
    }

    private func startMicrophoneMonitoring() {
        stopMicrophoneMonitoring()
        availableMicrophones = dependencies.availableMicrophones()
        let savedID = dependencies.selectedMicrophoneDeviceID()
        selectedMicrophoneDeviceID = RecordingAudioInputDevice.resolvedDeviceID(
            savedID: savedID,
            availableIDs: availableMicrophones.map(\.id)
        )
        let effectiveID = RecordingAudioInputDevice.effectiveDeviceID(
            savedID: selectedMicrophoneDeviceID,
            devices: availableMicrophones
        )
        micWarningState.start(activeDeviceID: effectiveID)
        lastMuteCheckTimestamp = -Double.infinity
        if availableMicrophones.isEmpty {
            micWarningState.handleDeviceListChanged(availableDeviceIDs: [])
        } else {
            let muted = dependencies.isMicrophoneMuted(effectiveID)
            micWarningState.handleMuteChanged(isMuted: muted)
        }
        syncMicrophoneWarningVisibility()

        restartMicrophoneLevelMonitor(deviceID: selectedMicrophoneDeviceID)
        micDeviceObserverTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await notification in NotificationCenter.default.notifications(named: AVCaptureDevice.wasDisconnectedNotification) {
                        let device = notification.object as? AVCaptureDevice
                        guard device == nil || device?.hasMediaType(.audio) == true else { continue }
                        let disconnectedID = device?.uniqueID
                        await MainActor.run { [weak self] in
                            self?.handleMicrophoneDeviceListChanged(disconnectedDeviceID: disconnectedID)
                        }
                    }
                }
                group.addTask {
                    for await notification in NotificationCenter.default.notifications(named: AVCaptureDevice.wasConnectedNotification) {
                        let device = notification.object as? AVCaptureDevice
                        guard device == nil || device?.hasMediaType(.audio) == true else { continue }
                        await MainActor.run { [weak self] in
                            self?.handleMicrophoneDeviceListChanged(disconnectedDeviceID: nil)
                        }
                    }
                }
            }
        }
    }

    private func restartMicrophoneLevelMonitor(deviceID: String?) {
        stopMicLevelMonitoring?()
        stopMicLevelMonitoring = dependencies.startMicrophoneLevelMonitoring(deviceID) { [weak self] level in
            self?.handleMicrophoneLevelSample(level)
        }
    }

    private func stopMicrophoneMonitoring() {
        micDeviceObserverTask?.cancel()
        micDeviceObserverTask = nil
        stopMicLevelMonitoring?()
        stopMicLevelMonitoring = nil
        micWarningState.stop()
        lastMuteCheckTimestamp = -Double.infinity
        syncMicrophoneWarningVisibility()
    }

    private var activeWarningKinds: RecordingHUDWarningKinds {
        var kinds: RecordingHUDWarningKinds = []
        if micWarningState.isMonitoring {
            if micWarningState.silenceDetector.isSilent { kinds.insert(.micSilence) }
            if micWarningState.isMuted { kinds.insert(.micMuted) }
            if micWarningState.isDisconnected { kinds.insert(.micDisconnected) }
        }
        if diskSpaceStatus.showsWarning {
            kinds.insert(.lowDiskSpace)
        }
        return kinds
    }

    private func syncMicrophoneWarningVisibility() {
        syncWarningVisibilityAndHUD()
    }

    private func syncWarningVisibilityAndHUD() {
        showsMicrophoneWarning = micWarningState.isWarningActive
        let currentKinds = activeWarningKinds
        let newlyTriggered = currentKinds.subtracting(lastObservedWarningKinds)
        lastObservedWarningKinds = currentKinds
        seenWarningKindsForTake.formUnion(currentKinds)

        guard areControlsHidden, state.isStarting || state.isCapturing else { return }
        let undismissedNew = newlyTriggered.subtracting(dismissedWarningKindsForTake)
        guard !undismissedNew.isEmpty else { return }

        dismissedWarningKindsForTake.formUnion(undismissedNew)
        showControls()
    }

    private func notifyNotEnoughDiskSpace(status: RecordingDiskSpaceStatus) {
        let body: String = if let formatted = status.formattedAvailableSpace {
            "At least 500 MB of free space is needed to start recording (\(formatted) available)."
        } else {
            "At least 500 MB of free space is needed to start recording."
        }
        Self.logger.error("Refusing to start recording due to low disk space: \(body, privacy: .public)")
        dependencies.postNotification("Not enough disk space", body)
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
