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

/// Result returned when stopping a recording session, preserving any captured timing even if an error occurred.
nonisolated struct RecordingSessionStopResult: Sendable {
    let timing: RecordingSessionTiming
    let error: (any Error)?

    init(timing: RecordingSessionTiming, error: (any Error)? = nil) {
        self.timing = timing
        self.error = error
    }
}

/// Typed errors surfaced by `ScreenRecordingSession`.
nonisolated enum ScreenRecordingSessionError: LocalizedError, Equatable, Sendable {
    case startTimedOut

    var errorDescription: String? {
        switch self {
        case .startTimedOut:
            "The recording source didn’t produce any frames in time. Make sure the selected window or display is visible and try again."
        }
    }
}

/// Minimal session interface used by `RecordingCoordinator` so recording lifecycle states can be unit-tested.
protocol RecordingSession: AnyObject {
    func start() async throws
    func stop() async -> RecordingSessionStopResult
}

/// Manages one live ScreenCaptureKit recording session (`SCStream` + `SCRecordingOutput` + video clock tap).
///
/// ScreenCaptureKit invokes `SCStreamOutput`, `SCStreamDelegate`, and `SCRecordingOutputDelegate` off the
/// main actor, so all delegate callbacks live on the `nonisolated` `ScreenRecordingSessionBridge` with `Mutex`-guarded state.
final class ScreenRecordingSession: RecordingSession {
    private static let logger = Logger(subsystem: "com.choiruladamm.macsnap", category: "recording")
    private static let startTimeout: Duration = .seconds(5)
    private static let finishTimeout: Duration = .seconds(5)
    private static let unstartedFinishTimeout: Duration = .milliseconds(500)

    private let stream: SCStream
    private let recordingOutput: SCRecordingOutput
    private let bridge: ScreenRecordingSessionBridge
    private let sampleQueue: DispatchQueue
    private let startTimeout: Duration
    private let finishTimeout: Duration
    private var didStop = false

    init(
        target: RecordingSourceTarget,
        outputURL: URL,
        frameRate: RecordingFrameRate,
        captureSystemAudio: Bool,
        captureMicrophone: Bool,
        startTimeout: Duration = ScreenRecordingSession.startTimeout,
        finishTimeout: Duration = ScreenRecordingSession.finishTimeout,
        onUnexpectedFailure: @escaping @Sendable (Error) -> Void
    ) throws {
        let streamConfig = SCStreamConfiguration()
        streamConfig.width = target.videoWidth
        streamConfig.height = target.videoHeight
        streamConfig.scalesToFit = true
        streamConfig.preservesAspectRatio = true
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

        let bridge = ScreenRecordingSessionBridge(onUnexpectedFailure: onUnexpectedFailure)
        let recordingOutput = SCRecordingOutput(configuration: recordingConfig, delegate: bridge)
        let stream = SCStream(filter: target.filter, configuration: streamConfig, delegate: bridge)
        let sampleQueue = DispatchQueue(label: "com.choiruladamm.macsnap.recording.sample-clock", qos: .userInteractive)

        try stream.addStreamOutput(bridge, type: .screen, sampleHandlerQueue: sampleQueue)
        try stream.addRecordingOutput(recordingOutput)

        self.stream = stream
        self.recordingOutput = recordingOutput
        self.bridge = bridge
        self.sampleQueue = sampleQueue
        self.startTimeout = startTimeout
        self.finishTimeout = finishTimeout
    }

    func start() async throws {
        try Task.checkCancellation()
        do {
            try await Self.startWithTimeout(timeout: startTimeout, bridge: bridge) { [stream, bridge] in
                try await stream.startCapture()
                // startCapture() can return after the timeout already ran stop(); don't leave the stream live.
                if bridge.isStopping { try? await stream.stopCapture() }
            }
        } catch {
            _ = await stop()
            throw error
        }
    }

    /// Runs `beginCapture` (e.g. `SCStream.startCapture()`) and waits for the recording output to start,
    /// enforcing a single shared `timeout` across both phases even if `beginCapture` hangs without
    /// honoring Swift task cancellation.
    static func startWithTimeout(
        timeout: Duration,
        bridge: ScreenRecordingSessionBridge,
        beginCapture: @escaping () async throws -> Void
    ) async throws {
        try Task.checkCancellation()

        struct StartWaitState {
            var continuation: CheckedContinuation<Void, Error>?
            var resolved = false
            var workerTask: Task<Void, Never>?
            var timeoutTask: Task<Void, Never>?
        }

        let waitState = Mutex<StartWaitState>(StartWaitState())

        let resolve: @Sendable (Result<Void, Error>) -> Void = { result in
            let pending: (
                continuation: CheckedContinuation<Void, Error>?,
                workerTask: Task<Void, Never>?,
                timeoutTask: Task<Void, Never>?
            ) = waitState.withLock { state in
                guard !state.resolved else { return (nil, nil, nil) }
                state.resolved = true
                let continuation = state.continuation
                let workerTask = state.workerTask
                let timeoutTask = state.timeoutTask
                state.continuation = nil
                state.workerTask = nil
                state.timeoutTask = nil
                return (continuation, workerTask, timeoutTask)
            }
            pending.workerTask?.cancel()
            pending.timeoutTask?.cancel()
            pending.continuation?.resume(with: result)
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let shouldStart: Bool = waitState.withLock { state in
                    if state.resolved {
                        return false
                    }
                    state.continuation = continuation
                    return true
                }
                guard shouldStart else {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                let timeoutTask = Task { @concurrent in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    bridge.markStartTimedOut()
                    resolve(.failure(ScreenRecordingSessionError.startTimedOut))
                }

                let workerTask = Task {
                    do {
                        try await beginCapture()
                        try Task.checkCancellation()
                        try await bridge.waitForStart(timeout: timeout)
                        resolve(.success(()))
                    } catch {
                        resolve(.failure(error))
                    }
                }

                let cancelImmediately: Bool = waitState.withLock { state in
                    if state.resolved {
                        return true
                    }
                    state.timeoutTask = timeoutTask
                    state.workerTask = workerTask
                    return false
                }
                if cancelImmediately {
                    timeoutTask.cancel()
                    workerTask.cancel()
                }
            }
        } onCancel: {
            bridge.cancelStartIfPending()
            resolve(.failure(CancellationError()))
        }
    }

    func stop() async -> RecordingSessionStopResult {
        guard !didStop else {
            return RecordingSessionStopResult(
                timing: bridge.currentTiming(recordedDuration: recordedDurationSeconds()),
                error: bridge.terminalError
            )
        }
        didStop = true
        bridge.markStopping()

        var stopError: Error?
        if !bridge.hasStreamStopped {
            do {
                try await stream.stopCapture()
            } catch {
                stopError = error
                Self.logger.error("SCStream stopCapture returned error: \(error.localizedDescription, privacy: .public)")
            }
        }

        let effectiveFinishTimeout = bridge.hasStarted ? finishTimeout : Self.unstartedFinishTimeout
        await bridge.waitForFinish(timeout: effectiveFinishTimeout)

        do {
            try stream.removeStreamOutput(bridge, type: .screen)
        } catch {
            Self.logger.debug("Ignoring removeStreamOutput error after stop: \(error.localizedDescription, privacy: .public)")
        }

        return RecordingSessionStopResult(
            timing: bridge.currentTiming(recordedDuration: recordedDurationSeconds()),
            error: bridge.terminalError ?? stopError
        )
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
nonisolated final class ScreenRecordingSessionBridge: NSObject, SCStreamDelegate, SCStreamOutput, SCRecordingOutputDelegate, Sendable {
    private struct State {
        var firstVideoFramePTS: Double?
        var fallbackStartHostTime: Double?
        var lastVideoFramePTS: Double?
        var hasStarted = false
        var hasStreamStopped = false
        var hasRecordingOutputFinished = false
        var isStopping = false
        var startCancelled = false
        var didNotifyUnexpectedFailure = false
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

    var hasStarted: Bool {
        state.withLock { $0.hasStarted }
    }

    var hasStreamStopped: Bool {
        state.withLock { $0.hasStreamStopped }
    }

    var hasRecordingOutputFinished: Bool {
        state.withLock { $0.hasRecordingOutputFinished }
    }

    var isStopping: Bool {
        state.withLock { $0.isStopping }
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

    func waitForStart(timeout: Duration) async throws {
        try Task.checkCancellation()
        let timeoutTaskSlot = Mutex<Task<Void, Never>?>(nil)
        defer {
            timeoutTaskSlot.withLock { task in
                task?.cancel()
                task = nil
            }
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let immediateResult: Result<Void, Error>? = state.withLock { state in
                    if let error = state.terminalError {
                        return .failure(error)
                    }
                    if state.hasStarted {
                        return .success(())
                    }
                    if state.startCancelled {
                        return .failure(CancellationError())
                    }
                    state.startContinuation = continuation
                    return nil
                }
                if let immediateResult {
                    continuation.resume(with: immediateResult)
                } else {
                    let task = Task { @concurrent [weak self] in
                        try? await Task.sleep(for: timeout)
                        self?.failStartIfPending(with: ScreenRecordingSessionError.startTimedOut)
                    }
                    timeoutTaskSlot.withLock { $0 = task }
                }
            }
        } onCancel: { [weak self] in
            self?.cancelStartIfPending()
        }
    }

    func waitForFinish(timeout: Duration) async {
        let timeoutTaskSlot = Mutex<Task<Void, Never>?>(nil)
        defer {
            timeoutTaskSlot.withLock { task in
                task?.cancel()
                task = nil
            }
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyFinished: Bool = state.withLock { state in
                if state.hasRecordingOutputFinished {
                    return true
                }
                state.finishContinuation = continuation
                return false
            }
            if alreadyFinished {
                continuation.resume()
            } else {
                let task = Task { @concurrent [weak self] in
                    try? await Task.sleep(for: timeout)
                    self?.resumeFinishContinuation()
                }
                timeoutTaskSlot.withLock { $0 = task }
            }
        }
    }

    func markStartTimedOut() {
        let continuation: CheckedContinuation<Void, Error>? = state.withLock { state in
            state.isStopping = true
            if state.terminalError == nil {
                state.terminalError = ScreenRecordingSessionError.startTimedOut
            }
            let pending = state.startContinuation
            state.startContinuation = nil
            return pending
        }
        continuation?.resume(throwing: ScreenRecordingSessionError.startTimedOut)
    }

    private func failStartIfPending(with error: Error) {
        let continuation: CheckedContinuation<Void, Error>? = state.withLock { state in
            guard let pending = state.startContinuation else { return nil }
            state.startContinuation = nil
            state.isStopping = true
            if state.terminalError == nil {
                state.terminalError = error
            }
            return pending
        }
        continuation?.resume(throwing: error)
    }

    func cancelStartIfPending() {
        let continuation: CheckedContinuation<Void, Error>? = state.withLock { state in
            state.startCancelled = true
            state.isStopping = true
            let pending = state.startContinuation
            state.startContinuation = nil
            return pending
        }
        continuation?.resume(throwing: CancellationError())
    }

    private func resumeFinishContinuation() {
        let continuation: CheckedContinuation<Void, Never>? = state.withLock { state in
            let pending = state.finishContinuation
            state.finishContinuation = nil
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
        handleRecordingDidStart()
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        handleRecordingDidFinish()
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        handleRecordingDidFail(error)
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        handleStreamDidStop(error)
    }

    // MARK: - Lifecycle Events (separated for unit testing)

    func handleRecordingDidStart() {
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

    func handleRecordingDidFinish() {
        let continuation: CheckedContinuation<Void, Never>? = state.withLock { state in
            state.hasRecordingOutputFinished = true
            let pending = state.finishContinuation
            state.finishContinuation = nil
            return pending
        }
        continuation?.resume()
    }

    /// `SCRecordingOutput` itself failed, so it will not emit `recordingOutputDidFinishRecording`.
    func handleRecordingDidFail(_ error: Error) {
        let outcome: (
            startContinuation: CheckedContinuation<Void, Error>?,
            finishContinuation: CheckedContinuation<Void, Never>?,
            shouldNotifyUnexpected: Bool
        ) = state.withLock { state in
            if state.terminalError == nil {
                state.terminalError = error
            }
            state.hasRecordingOutputFinished = true
            let startCont = state.startContinuation
            state.startContinuation = nil
            let finishCont = state.finishContinuation
            state.finishContinuation = nil
            let shouldNotify = !state.isStopping && startCont == nil && !state.didNotifyUnexpectedFailure
            if shouldNotify {
                state.didNotifyUnexpectedFailure = true
            }
            return (startCont, finishCont, shouldNotify)
        }

        outcome.startContinuation?.resume(throwing: error)
        outcome.finishContinuation?.resume()
        if outcome.shouldNotifyUnexpected {
            onUnexpectedFailure(error)
        }
    }

    /// `SCStream` stopped unexpectedly; `SCRecordingOutput` may still be finalizing the MP4 container.
    func handleStreamDidStop(_ error: Error) {
        let outcome: (
            startContinuation: CheckedContinuation<Void, Error>?,
            shouldNotifyUnexpected: Bool
        ) = state.withLock { state in
            state.hasStreamStopped = true
            if state.terminalError == nil {
                state.terminalError = error
            }
            let startCont = state.startContinuation
            state.startContinuation = nil
            let shouldNotify = !state.isStopping && startCont == nil && !state.didNotifyUnexpectedFailure
            if shouldNotify {
                state.didNotifyUnexpectedFailure = true
            }
            return (startCont, shouldNotify)
        }

        outcome.startContinuation?.resume(throwing: error)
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
