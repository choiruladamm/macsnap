import AVFoundation
import CoreMedia
import Foundation
import OSLog
import ScreenCaptureKit
import Synchronization

/// Snapshot of video-timeline anchor timestamps and encoded duration reported when a recording stops.
nonisolated struct RecordingSessionTiming: Equatable, Sendable {
    let firstVideoFramePTS: Double?
    let fallbackStartHostTime: Double?
    let lastVideoFramePTS: Double?
    let recordedDuration: Double?
}

/// Manages one live ScreenCaptureKit recording session (`SCStream` + `SCRecordingOutput` + video clock tap).
///
/// ScreenCaptureKit invokes `SCStreamOutput`, `SCStreamDelegate`, and `SCRecordingOutputDelegate` off the
/// main actor, so all delegate callbacks live on the `nonisolated` `StreamBridge` with `Mutex`-guarded state.
final class ScreenRecordingSession {
    private static let logger = Logger(subsystem: "com.choiruladamm.macsnap", category: "recording")
    private static let finishTimeout: Duration = .seconds(5)

    private let stream: SCStream
    private let recordingOutput: SCRecordingOutput
    private let bridge: StreamBridge
    private let sampleQueue: DispatchQueue
    private var didStop = false

    init(
        target: RecordingSourceTarget,
        outputURL: URL,
        frameRate: RecordingFrameRate,
        captureSystemAudio: Bool,
        captureMicrophone: Bool,
        onUnexpectedFailure: @escaping @Sendable (Error) -> Void
    ) throws {
        let streamConfig = SCStreamConfiguration()
        streamConfig.width = target.videoWidth
        streamConfig.height = target.videoHeight
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(frameRate.rawValue))
        streamConfig.showsCursor = false
        streamConfig.capturesAudio = captureSystemAudio
        streamConfig.excludesCurrentProcessAudio = true
        streamConfig.captureMicrophone = captureMicrophone
        streamConfig.queueDepth = 6

        if let sourceRect = target.streamSourceRect {
            streamConfig.sourceRect = sourceRect
        }

        let recordingConfig = SCRecordingOutputConfiguration()
        recordingConfig.outputURL = outputURL
        if recordingConfig.availableOutputFileTypes.contains(.mp4) {
            recordingConfig.outputFileType = .mp4
        }
        if recordingConfig.availableVideoCodecTypes.contains(.h264) {
            recordingConfig.videoCodecType = .h264
        }

        let bridge = StreamBridge(onUnexpectedFailure: onUnexpectedFailure)
        let recordingOutput = SCRecordingOutput(configuration: recordingConfig, delegate: bridge)
        let stream = SCStream(filter: target.filter, configuration: streamConfig, delegate: bridge)
        let sampleQueue = DispatchQueue(label: "com.choiruladamm.macsnap.recording.sample-clock", qos: .userInteractive)

        try stream.addStreamOutput(bridge, type: .screen, sampleHandlerQueue: sampleQueue)
        try stream.addRecordingOutput(recordingOutput)

        self.stream = stream
        self.recordingOutput = recordingOutput
        self.bridge = bridge
        self.sampleQueue = sampleQueue
    }

    func start() async throws {
        try await stream.startCapture()
        try await bridge.waitForStart()
    }

    func stop() async throws -> RecordingSessionTiming {
        guard !didStop else {
            return bridge.currentTiming(recordedDuration: recordedDurationSeconds())
        }
        didStop = true
        bridge.markStopping()

        var stopError: Error?
        do {
            try await stream.stopCapture()
        } catch {
            stopError = error
            Self.logger.error("SCStream stopCapture returned error: \(error.localizedDescription, privacy: .public)")
        }

        await bridge.waitForFinish(timeout: Self.finishTimeout)

        do {
            try stream.removeStreamOutput(bridge, type: .screen)
        } catch {
            Self.logger.debug("Ignoring removeStreamOutput error after stop: \(error.localizedDescription, privacy: .public)")
        }

        if let finishError = bridge.terminalError {
            throw finishError
        }
        if let stopError {
            throw stopError
        }

        return bridge.currentTiming(recordedDuration: recordedDurationSeconds())
    }

    private func recordedDurationSeconds() -> Double? {
        let duration = recordingOutput.recordedDuration
        guard duration.isValid, !duration.isIndefinite, duration.seconds.isFinite, duration.seconds > 0 else {
            return nil
        }
        return duration.seconds
    }
}

/// Nonisolated delegate bridge for `SCStream` and `SCRecordingOutput`.
///
/// Because the app target uses `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, marking this bridge
/// `nonisolated` prevents Swift 6 executor assertions when ScreenCaptureKit calls delegate methods
/// on background queues.
private nonisolated final class StreamBridge: NSObject, SCStreamDelegate, SCStreamOutput, SCRecordingOutputDelegate, Sendable {
    private struct State {
        var firstVideoFramePTS: Double?
        var fallbackStartHostTime: Double?
        var lastVideoFramePTS: Double?
        var hasStarted = false
        var hasFinished = false
        var isStopping = false
        var terminalError: Error?
        var startContinuation: CheckedContinuation<Void, Error>?
        var finishContinuation: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex<State>(State())
    private let onUnexpectedFailure: @Sendable (Error) -> Void

    init(onUnexpectedFailure: @escaping @Sendable (Error) -> Void) {
        self.onUnexpectedFailure = onUnexpectedFailure
    }

    var terminalError: Error? {
        state.withLock { $0.terminalError }
    }

    func markStopping() {
        state.withLock { $0.isStopping = true }
    }

    func currentTiming(recordedDuration: Double?) -> RecordingSessionTiming {
        state.withLock { state in
            RecordingSessionTiming(
                firstVideoFramePTS: state.firstVideoFramePTS,
                fallbackStartHostTime: state.fallbackStartHostTime,
                lastVideoFramePTS: state.lastVideoFramePTS,
                recordedDuration: recordedDuration
            )
        }
    }

    func waitForStart() async throws {
        try await withCheckedThrowingContinuation { continuation in
            let immediateResult: Result<Void, Error>? = state.withLock { state in
                if let error = state.terminalError {
                    return .failure(error)
                }
                if state.hasStarted {
                    return .success(())
                }
                state.startContinuation = continuation
                return nil
            }
            if let immediateResult {
                continuation.resume(with: immediateResult)
            }
        }
    }

    func waitForFinish(timeout: Duration) async {
        let timeoutTask = Task { @concurrent [weak self] in
            try? await Task.sleep(for: timeout)
            self?.resumeFinishIfPending()
        }
        defer { timeoutTask.cancel() }

        await withCheckedContinuation { continuation in
            let alreadyFinished: Bool = state.withLock { state in
                if state.hasFinished {
                    return true
                }
                state.finishContinuation = continuation
                return false
            }
            if alreadyFinished {
                continuation.resume()
            }
        }
    }

    private func resumeFinishIfPending() {
        let continuation: CheckedContinuation<Void, Never>? = state.withLock { state in
            let pending = state.finishContinuation
            state.finishContinuation = nil
            state.hasFinished = true
            return pending
        }
        continuation?.resume()
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, isCompleteVideoFrame(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, !pts.isIndefinite, pts.seconds.isFinite else { return }
        let seconds = pts.seconds

        state.withLock { state in
            if state.firstVideoFramePTS == nil {
                state.firstVideoFramePTS = seconds
            }
            if let last = state.lastVideoFramePTS {
                state.lastVideoFramePTS = max(last, seconds)
            } else {
                state.lastVideoFramePTS = seconds
            }
        }
    }

    // MARK: - SCRecordingOutputDelegate

    func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        let hostTime = RecordingTimelineClock.currentHostTimeSeconds()
        let continuation: CheckedContinuation<Void, Error>? = state.withLock { state in
            state.hasStarted = true
            if state.fallbackStartHostTime == nil {
                state.fallbackStartHostTime = hostTime
            }
            let pending = state.startContinuation
            state.startContinuation = nil
            return pending
        }
        continuation?.resume()
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        resumeFinishIfPending()
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        handleFailure(error)
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        handleFailure(error)
    }

    private func handleFailure(_ error: Error) {
        let outcome: (
            startContinuation: CheckedContinuation<Void, Error>?,
            finishContinuation: CheckedContinuation<Void, Never>?,
            shouldNotifyUnexpected: Bool
        ) = state.withLock { state in
            if state.terminalError == nil {
                state.terminalError = error
            }
            state.hasFinished = true
            let startCont = state.startContinuation
            state.startContinuation = nil
            let finishCont = state.finishContinuation
            state.finishContinuation = nil
            let notifyUnexpected = !state.isStopping && startCont == nil
            return (startCont, finishCont, notifyUnexpected)
        }

        outcome.startContinuation?.resume(throwing: error)
        outcome.finishContinuation?.resume()
        if outcome.shouldNotifyUnexpected {
            onUnexpectedFailure(error)
        }
    }

    private func isCompleteVideoFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard CMSampleBufferIsValid(sampleBuffer),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let first = attachments.first,
              let rawStatus = first[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus) else {
            return false
        }
        return status == .complete
    }
}
