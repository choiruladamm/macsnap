import AVFoundation
import Foundation
import Observation
import OSLog

/// Coordinates the full F8a screen recording lifecycle: source selection, countdown,
/// `SCStream` + `SCRecordingOutput` capture, event monitoring, elapsed timer, and `.events.json` export.
@Observable
final class RecordingCoordinator {
    static let shared = RecordingCoordinator()
    static let didFinishRecordingNotification = Notification.Name("com.choiruladamm.macsnap.didFinishRecording")

    private static let logger = Logger(subsystem: "com.choiruladamm.macsnap", category: "recording")
    private static let countdownDurationSeconds = 3

    private(set) var state: RecordingState = .idle
    private(set) var elapsedSeconds = 0

    @ObservationIgnored private var areaOverlay: RecordingAreaOverlayController?
    @ObservationIgnored private var windowPicker: RecordingWindowPickerController?
    @ObservationIgnored private var countdownController: RecordingCountdownController?
    @ObservationIgnored private var activeSession: ScreenRecordingSession?
    @ObservationIgnored private var activeContext: ActiveRecordingContext?
    @ObservationIgnored private var elapsedTimerTask: Task<Void, Never>?

    private struct ActiveRecordingContext {
        let videoURL: URL
        let target: RecordingSourceTarget
        let frameRate: RecordingFrameRate
        let audioMetadata: RecordingEventLog.AudioMetadata
        let eventWriter: RecordingEventLogWriter
        let eventMonitor: RecordingEventMonitor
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

        guard ScreenPermission.isGranted else {
            ScreenPermission.requestIfNeeded()
            return
        }

        state = .selecting(mode)
        let target: RecordingSourceTarget?
        do {
            target = try await selectTarget(for: mode)
        } catch {
            state = .idle
            Self.logger.error("Failed to resolve recording source: \(error.localizedDescription, privacy: .public)")
            Notifier.post("Recording couldn’t start", body: error.localizedDescription)
            return
        }

        guard let target, state == .selecting(mode) else {
            if state == .selecting(mode) {
                state = .idle
            }
            return
        }

        let captureSystemAudio = AppPreferences.recordSystemAudio
        let microphoneRequested = AppPreferences.recordMicrophone
        let captureMicrophone = await resolveMicrophoneCapture(requested: microphoneRequested)

        if AppPreferences.recordingCountdownEnabled {
            let countdown = RecordingCountdownController()
            countdownController = countdown
            let completed = await countdown.run(
                seconds: Self.countdownDurationSeconds,
                centeredIn: target.overlayAnchorRectAppKit
            ) { [weak self] remaining in
                self?.state = .countdown(remaining: remaining, mode: mode)
            }
            countdownController = nil
            guard completed else {
                state = .idle
                return
            }
        }

        await beginRecording(
            target: target,
            captureSystemAudio: captureSystemAudio,
            microphoneRequested: microphoneRequested,
            captureMicrophone: captureMicrophone
        )
    }

    func stop() async {
        switch state {
        case .idle, .stopping:
            return
        case .selecting:
            areaOverlay?.cancel()
            windowPicker?.cancel()
            state = .idle
            return
        case .countdown:
            countdownController?.cancel()
            state = .idle
            return
        case .recording:
            await finishActiveRecording(failureMessage: nil)
        }
    }

    func stopImmediatelyForTermination() {
        areaOverlay?.cancel()
        windowPicker?.cancel()
        countdownController?.cancel()
        RecordingPostStopController.shared.cancelIfRunning()
        elapsedTimerTask?.cancel()
        elapsedTimerTask = nil
        activeContext?.eventMonitor.stop()
        activeContext = nil
        activeSession = nil
        state = .idle
        elapsedSeconds = 0
    }

    private func selectTarget(for mode: RecordingSourceMode) async throws -> RecordingSourceTarget? {
        switch mode {
        case .screen:
            return try await RecordingSourceResolver.resolveScreenTarget()
        case .area:
            let overlay = RecordingAreaOverlayController()
            areaOverlay = overlay
            let selection = await overlay.selectArea()
            areaOverlay = nil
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
            windowPicker = nil
            guard let selectedWindowID else { return nil }
            return try await RecordingSourceResolver.resolveWindowTarget(windowID: selectedWindowID)
        }
    }

    private func resolveMicrophoneCapture(requested: Bool) async -> Bool {
        guard requested else { return false }
        let granted = await MicrophonePermission.requestAccessIfNeeded()
        if !granted {
            Notifier.post(
                "Recording without microphone",
                body: "Microphone permission is off. Enable MacSnap in System Settings → Privacy & Security → Microphone."
            )
        }
        return granted
    }

    private func beginRecording(
        target: RecordingSourceTarget,
        captureSystemAudio: Bool,
        microphoneRequested: Bool,
        captureMicrophone: Bool
    ) async {
        let folderURL = SaveFolder.prepareForCapture()
        let videoURL = RecordingFileNaming.uniqueVideoURL(in: folderURL, for: .now)
        let frameRate = AppPreferences.recordingFrameRate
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
        let eventMonitor = RecordingEventMonitor(
            mapper: mapper,
            writer: eventWriter,
            trackedWindowID: target.trackedWindowID,
            displayBoundsCG: target.displayBoundsCG,
            scaleFactor: target.scaleFactor
        )

        do {
            let session = try ScreenRecordingSession(
                target: target,
                outputURL: videoURL,
                frameRate: frameRate,
                captureSystemAudio: captureSystemAudio,
                captureMicrophone: captureMicrophone
            ) { [weak self] error in
                Task { @MainActor in
                    await self?.handleUnexpectedStreamFailure(error)
                }
            }

            eventMonitor.start()
            try await session.start()

            activeSession = session
            activeContext = ActiveRecordingContext(
                videoURL: videoURL,
                target: target,
                frameRate: frameRate,
                audioMetadata: audioMetadata,
                eventWriter: eventWriter,
                eventMonitor: eventMonitor
            )
            elapsedSeconds = 0
            state = .recording(startedAt: .now, mode: target.mode)
            startElapsedTimer()
        } catch {
            eventMonitor.stop()
            try? FileManager.default.removeItem(at: videoURL)
            state = .idle
            elapsedSeconds = 0
            Self.logger.error("Failed to start screen recording: \(error.localizedDescription, privacy: .public)")
            Notifier.post("Recording couldn’t start", body: error.localizedDescription)
        }
    }

    private func handleUnexpectedStreamFailure(_ error: Error) async {
        guard state.isRecording else { return }
        Self.logger.error("Screen recording interrupted: \(error.localizedDescription, privacy: .public)")
        await finishActiveRecording(failureMessage: error.localizedDescription)
    }

    private func finishActiveRecording(failureMessage: String?) async {
        guard let session = activeSession, let context = activeContext else {
            state = .idle
            elapsedSeconds = 0
            return
        }

        state = .stopping
        elapsedTimerTask?.cancel()
        elapsedTimerTask = nil
        context.eventMonitor.stop()

        let stopHostTime = RecordingTimelineClock.currentHostTimeSeconds()
        var sessionTiming = RecordingSessionTiming(
            firstVideoFramePTS: nil,
            fallbackStartHostTime: nil,
            lastVideoFramePTS: nil,
            recordedDuration: nil
        )
        var stopErrorMessage = failureMessage

        do {
            sessionTiming = try await session.stop()
        } catch {
            Self.logger.error("Error stopping recording session: \(error.localizedDescription, privacy: .public)")
            if stopErrorMessage == nil {
                stopErrorMessage = error.localizedDescription
            }
        }

        activeSession = nil
        activeContext = nil

        let videoSize = (try? context.videoURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let videoExists = FileManager.default.fileExists(atPath: context.videoURL.path(percentEncoded: false)) && videoSize > 0
        if videoExists {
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
                keyTimingEnabled: context.eventMonitor.keyTimingEnabled,
                encodedDuration: finalDuration,
                stopHostTime: stopHostTime
            )

            let sidecarURL = RecordingFileNaming.eventsSidecarURL(for: context.videoURL)
            do {
                try await Self.writeEventLog(log, to: sidecarURL)
            } catch {
                Self.logger.error("Failed to write event log sidecar: \(error.localizedDescription, privacy: .public)")
            }

            NotificationCenter.default.post(name: Self.didFinishRecordingNotification, object: context.videoURL)

            if let stopErrorMessage {
                Notifier.post("Recording stopped early", body: "\(stopErrorMessage) · Saved \(context.videoURL.lastPathComponent)")
            } else if AppPreferences.showCaptureNotification {
                let folderDisplayPath = SaveFolder.displayPath(for: context.videoURL.deletingLastPathComponent())
                Notifier.post("Recording saved", body: "\(context.videoURL.lastPathComponent) · \(folderDisplayPath)")
            }

            RecordingPostStopController.shared.present(
                masterVideoURL: context.videoURL,
                eventLog: log,
                autoStartExport: AppPreferences.recordingAutoExportOnStop
            )
        } else if let stopErrorMessage {
            Notifier.post("Recording failed", body: stopErrorMessage)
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
