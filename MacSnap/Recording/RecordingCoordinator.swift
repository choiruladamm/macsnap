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
                }
            )
        }
    }

    private(set) var state: RecordingState = .idle {
        didSet {
            if oldValue.acceptsStopHotkey != state.acceptsStopHotkey {
                updateStopRecordingHotkey()
            }
        }
    }
    private(set) var elapsedSeconds = 0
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
        case .recording, .stopping:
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
            return Duration.seconds(clamped).formatted(.time(pattern: .hourMinuteSecond(padHourToLength: 2)))
        }
        return Duration.seconds(clamped).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 2)))
    }

    func start(_ mode: RecordingSourceMode) async {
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

        state = .starting(mode)
        let captureSystemAudio = dependencies.recordSystemAudio()
        let microphoneRequested = dependencies.recordMicrophone()
        let captureMicrophone = await resolveMicrophoneCapture(requested: microphoneRequested, attemptID: attemptID)

        guard isAttemptActive(attemptID) else { return }

        if dependencies.isCountdownEnabled() {
            let countdown = RecordingCountdownController()
            countdownController = countdown
            let completed = await countdown.run(
                seconds: Self.countdownDurationSeconds,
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
        case .recording:
            await finishActiveRecording(failureMessage: nil)
        case .stopping:
            if let activeFinishTask {
                await activeFinishTask.value
            } else if isStartingSession {
                await waitForStartCleanupIfNeeded()
            }
        }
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
        state = .idle
        elapsedSeconds = 0
    }

    private func beginAttempt() -> UInt64 {
        nextAttemptID &+= 1
        activeAttemptID = nextAttemptID
        pendingUnexpectedFailure = nil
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
        guard state.isRecording else { return }
        Self.logger.error("Screen recording interrupted: \(error.localizedDescription, privacy: .public)")
        await finishActiveRecording(failureMessage: error.localizedDescription)
    }

    private func finishActiveRecording(failureMessage: String?) async {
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
            await performFinish(session: session, context: context, failureMessage: failureMessage)
        }
        activeFinishTask = finishTask
        await finishTask.value
        if activeFinishTask == finishTask {
            activeFinishTask = nil
        }
    }

    private func performFinish(
        session: any RecordingSession,
        context: ActiveRecordingContext,
        failureMessage: String?
    ) async {
        state = .stopping
        activeSession = nil
        activeContext = nil
        clearAttemptIfActive(context.attemptID)
        elapsedTimerTask?.cancel()
        elapsedTimerTask = nil
        context.eventMonitor.stop()

        let stopHostTime = RecordingTimelineClock.currentHostTimeSeconds()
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

    private func startElapsedTimer() {
        elapsedTimerTask?.cancel()
        elapsedTimerTask = Task { [weak self] in
            let clock = ContinuousClock()
            let startInstant = clock.now
            var nextSecond = 1

            while !Task.isCancelled {
                do {
                    try await clock.sleep(until: startInstant + .seconds(nextSecond))
                } catch {
                    break
                }
                guard let self, self.state.isRecording else { break }
                self.elapsedSeconds = nextSecond
                nextSecond += 1
            }
        }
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
