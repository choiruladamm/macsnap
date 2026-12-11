import AppKit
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
    /// Where each part of a paused take sits in the joined file. Empty when the take never paused.
    var segments: [RecordingTimelineSegment] = []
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
    /// The joined file holds only the part before the first pause; `savedParts` are the later parts
    /// kept next to it.
    /// `keptFolder` is set when some parts couldn't be moved and were left in that folder.
    case segmentJoinFailed(savedParts: [String], keptFolder: String? = nil)

    var errorDescription: String? {
        switch self {
        case .startTimedOut:
            "The recording source didn’t produce any frames in time. Make sure the selected window or display is visible and try again."
        case let .segmentJoinFailed(savedParts, keptFolder):
            [
                "The paused parts of the recording couldn’t be joined. The recording holds the part before the first pause.",
                savedParts.isEmpty
                    ? nil
                    : (keptFolder == nil
                        ? "The rest was saved next to it as \(savedParts.joined(separator: ", "))."
                        : "Some parts were saved next to it as \(savedParts.joined(separator: ", "))."),
                keptFolder.map {
                    savedParts.isEmpty
                        ? "The later parts couldn’t be moved and are still in \($0)."
                        : "The remaining parts couldn’t be moved and are still in \($0)."
                },
            ]
            .compactMap(\.self)
            .joined(separator: " ")
        }
    }
}

/// Minimal session interface used by `RecordingCoordinator` so recording lifecycle states can be unit-tested.
protocol RecordingSession: AnyObject {
    /// Starts capture (screen, audio, microphone) without writing, so `start()` is quick. Called when the
    /// countdown begins; the warm-up hides the microphone's cold start. `stop()` tears it down.
    func prepare()
    /// Points a prepared session at a new file before `start()`, so the name carries the take's real start time.
    func setOutputURL(_ url: URL)
    func start() async throws
    func stop() async -> RecordingSessionStopResult
    /// Stops writing frames and audio; the stream keeps running so resuming is instant.
    func pause() async throws
    /// Starts writing again. The finished file has no gap where the pause was.
    func resume() async throws
    /// Stops capture and throws the take away without finalizing it.
    func discard() async
    /// Switches the live microphone capture device without interrupting the recording.
    func switchMicrophone(deviceID: String?) async throws
}

extension RecordingSession {
    func prepare() {}
    func setOutputURL(_ url: URL) {}
    func pause() async throws {}
    func resume() async throws {}
    func discard() async {
        _ = await stop()
    }
    func switchMicrophone(deviceID: String?) async throws {}
}

/// Manages one live ScreenCaptureKit recording session (`SCStream` + `SCRecordingOutput` + video clock tap).
///
/// ScreenCaptureKit invokes `SCStreamOutput`, `SCStreamDelegate`, and `SCRecordingOutputDelegate` off the
/// main actor, so all delegate callbacks live on the `nonisolated` `ScreenRecordingSessionBridge` with `Mutex`-guarded state.
final class ScreenRecordingSession: RecordingSession {
    private nonisolated static let logger = Logger(subsystem: "com.choiruladamm.macsnap", category: "recording")
    private static let startTimeout: Duration = .seconds(5)
    /// How long a warm start waits for `SCRecordingOutput` to report it started before treating the attach as
    /// the start. ScreenCaptureKit only sends frames when pixels change, so a still window may never report one.
    private static let warmStartGrace: Duration = .milliseconds(1500)
    private static let finishTimeout: Duration = .seconds(5)
    private static let unstartedFinishTimeout: Duration = .milliseconds(500)

    private let stream: SCStream
    private let streamConfig: SCStreamConfiguration
    private let targetMode: RecordingSourceMode
    private let targetDisplayID: CGDirectDisplayID
    private let captureFilterOptions: RecordingCaptureFilterOptions
    private var recordingOutput: SCRecordingOutput
    /// Every output this take used, kept alive so their identities stay unique for the bridge.
    private var segmentOutputs: [SCRecordingOutput] = []
    private let bridge: ScreenRecordingSessionBridge
    private let sampleQueue: DispatchQueue
    private let startTimeout: Duration
    private let finishTimeout: Duration
    private var outputURL: URL
    private var didStop = false
    private var isDiscarding = false
    private var isPaused = false
    /// Pause writes each resumed stretch to its own file; `stop()` joins them into `outputURL`.
    /// The first segment is `outputURL` itself, so a take that never paused needs no join.
    private var segmentURLs: [URL]
    private var segmentDirectory: URL?
    private var completedSegmentsDuration = 0.0
    /// `recordedDuration` of each closed segment, used if joining fails.
    private var closedSegmentDurations: [Double] = []
    private var pauseTransition: Task<Void, Error>?
    /// `startCapture()` begun by `prepare()`; `start()` waits for it, then attaches the first recording output.
    private var prepareTask: Task<Void, Error>?
    /// The first recording output was added to the stream (it isn't while the stream only warms up).
    private var isOutputAttached = false
    private var filterRefreshTask: Task<Void, Never>?
    private var ownWindowRefreshTask: Task<Void, Never>?

    init(
        target: RecordingSourceTarget,
        outputURL: URL,
        frameRate: RecordingFrameRate,
        captureSystemAudio: Bool,
        captureMicrophone: Bool,
        microphoneDeviceID: String? = nil,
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
        if captureMicrophone,
           let resolvedMicID = RecordingAudioInputDevice.resolvedCaptureDeviceID(for: microphoneDeviceID) {
            streamConfig.microphoneCaptureDeviceID = resolvedMicID
        }
        streamConfig.queueDepth = 6

        if let sourceRect = target.streamSourceRect {
            streamConfig.sourceRect = sourceRect
        }

        let bridge = ScreenRecordingSessionBridge(onUnexpectedFailure: onUnexpectedFailure)
        let recordingOutput = SCRecordingOutput(configuration: Self.recordingConfiguration(outputURL: outputURL), delegate: bridge)
        let stream = SCStream(filter: target.filter, configuration: streamConfig, delegate: bridge)
        let sampleQueue = DispatchQueue(label: "com.choiruladamm.macsnap.recording.sample-clock", qos: .userInteractive)

        try stream.addStreamOutput(bridge, type: .screen, sampleHandlerQueue: sampleQueue)
        bridge.registerOutput(ObjectIdentifier(recordingOutput), segment: 0)

        self.stream = stream
        self.streamConfig = streamConfig
        self.targetMode = target.mode
        self.targetDisplayID = target.sourceMetadata.displayID
        self.captureFilterOptions = target.captureFilterOptions
        self.recordingOutput = recordingOutput
        self.segmentOutputs = [recordingOutput]
        self.bridge = bridge
        self.sampleQueue = sampleQueue
        self.startTimeout = startTimeout
        self.finishTimeout = finishTimeout
        self.outputURL = outputURL
        self.segmentURLs = [outputURL]
    }

    private static func recordingConfiguration(outputURL: URL) -> SCRecordingOutputConfiguration {
        let recordingConfig = SCRecordingOutputConfiguration()
        recordingConfig.outputURL = outputURL
        if recordingConfig.availableOutputFileTypes.contains(.mp4) {
            recordingConfig.outputFileType = .mp4
        }
        if recordingConfig.availableVideoCodecTypes.contains(.h264) {
            recordingConfig.videoCodecType = .h264
        }
        return recordingConfig
    }

    func pause() async throws {
        guard !didStop, !isPaused, pauseTransition == nil else { return }
        let task = Task { try await self.closeCurrentSegment() }
        pauseTransition = task
        defer { pauseTransition = nil }
        try await task.value
    }

    func resume() async throws {
        guard !didStop, isPaused, pauseTransition == nil else { return }
        let task = Task { try await self.openNextSegment() }
        pauseTransition = task
        defer { pauseTransition = nil }
        try await task.value
    }

    func discard() async {
        isDiscarding = true
        _ = await stop()
    }

    func switchMicrophone(deviceID: String?) async throws {
        guard !didStop, streamConfig.captureMicrophone else { return }
        streamConfig.microphoneCaptureDeviceID = RecordingAudioInputDevice.resolvedCaptureDeviceID(for: deviceID)
        try await stream.updateConfiguration(streamConfig)
    }

    /// Removing the recording output finalizes the current segment file while `SCStream` keeps running.
    private func closeCurrentSegment() async throws {
        // A segment that never started (static screen since resume) may never report finishing.
        let timeout = bridge.currentSegmentIsLive ? finishTimeout : Self.unstartedFinishTimeout
        try stream.removeRecordingOutput(recordingOutput)
        // Frames arriving while finalizing or paused must not become this segment's start.
        bridge.clearPendingSegmentStart()
        await bridge.waitForFinish(timeout: timeout)
        bridge.markSegmentClosed()
        let duration = Self.positiveSeconds(recordingOutput.recordedDuration) ?? 0
        completedSegmentsDuration += duration
        closedSegmentDurations.append(duration)
        isPaused = true
    }

    private func openNextSegment() async throws {
        let directory = try segmentDirectory ?? Self.makeSegmentDirectory()
        segmentDirectory = directory
        let url = directory.appending(path: "segment-\(segmentURLs.count).mp4")
        let output = SCRecordingOutput(configuration: Self.recordingConfiguration(outputURL: url), delegate: bridge)
        let segment = bridge.prepareForNextSegment(addedAtHostTime: RecordingTimelineClock.currentHostTimeSeconds())
        let outputID = ObjectIdentifier(output)
        bridge.registerOutput(outputID, segment: segment)
        do {
            try stream.addRecordingOutput(output)
        } catch {
            bridge.rollbackFailedNextSegment(output: outputID)
            throw error
        }
        segmentOutputs.append(output)
        recordingOutput = output
        segmentURLs.append(url)
        // No wait for the first frame: ScreenCaptureKit only sends frames when pixels change, so a static
        // screen after resume is normal. The segment's timeline starts at its first real frame.
        isPaused = false
    }

    private static func makeSegmentDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "macsnap-recording-segments-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func prepare() {
        guard prepareTask == nil, !didStop, !isOutputAttached else { return }
        // Frames from the warm-up never reach the file; they must not set the take's first-frame time either.
        bridge.holdFramesUntilArmed()
        prepareTask = Task { [stream, bridge] in
            try await Self.warmUp(
                startCapture: { try await stream.startCapture() },
                stopCapture: { try? await stream.stopCapture() },
                isStopping: { bridge.isStopping }
            )
        }
    }

    /// Starts capture for a warm-up. If `stop()` ran while the start was in flight (it doesn't wait for a start
    /// that hangs), the stream is stopped again as soon as the start returns, so it can't stay live.
    nonisolated static func warmUp(
        startCapture: () async throws -> Void,
        stopCapture: () async -> Void,
        isStopping: () -> Bool
    ) async throws {
        try await startCapture()
        if isStopping() { await stopCapture() }
    }

    /// Waits for an in-flight warm-up start, but never longer than `timeout`: a `startCapture()` that never
    /// returns must not keep `stop()` (and the coordinator) waiting forever.
    /// Not a task group: a group waits for every child, and awaiting a hung task's value can't be cancelled.
    nonisolated static func waitForWarmUp(_ task: Task<Void, Error>, atMost timeout: Duration) async {
        let pending = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let resumeOnce: @Sendable () -> Void = {
            pending.withLock { slot in
                let continuation = slot
                slot = nil
                return continuation
            }?.resume()
        }
        var timer: Task<Void, Never>?
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            pending.withLock { $0 = continuation }
            timer = Task { @concurrent in
                try? await Task.sleep(for: timeout)
                resumeOnce()
            }
            // Ends with the warm-up; if that start hangs, this waiter stays parked but nothing waits on it.
            Task { @concurrent in
                _ = try? await task.value
                resumeOnce()
            }
        }
        timer?.cancel()
    }

    func setOutputURL(_ url: URL) {
        guard !isOutputAttached, !didStop, url != outputURL else { return }
        let output = SCRecordingOutput(configuration: Self.recordingConfiguration(outputURL: url), delegate: bridge)
        bridge.registerOutput(ObjectIdentifier(output), segment: 0)
        recordingOutput = output
        segmentOutputs = [output]
        outputURL = url
        segmentURLs = [url]
    }

    func start() async throws {
        try Task.checkCancellation()
        do {
            bridge.markStartRequested(atHostTime: RecordingTimelineClock.currentHostTimeSeconds(), warm: prepareTask != nil)
            if let prepareTask {
                // Warm stream: wait for the warm-up (within the start timeout), attach the file, then wait for
                // the output's real start, so the HUD shows "Starting" until the file is being written.
                var graceTask: Task<Void, Never>?
                defer { graceTask?.cancel() }
                try await Self.startWithTimeout(timeout: startTimeout, bridge: bridge) { [self, stream, bridge, recordingOutput] in
                    try await prepareTask.value
                    try Task.checkCancellation()
                    guard !bridge.isStopping else { throw CancellationError() }
                    bridge.armFrames(atHostTime: RecordingTimelineClock.currentHostTimeSeconds())
                    try stream.addRecordingOutput(recordingOutput)
                    isOutputAttached = true
                    // A still screen sends no frames, so the output may not report a start; after a grace
                    // period treat the attach as the start, like a resumed segment, rather than fail the take.
                    graceTask = Task { @concurrent [bridge] in
                        try? await Task.sleep(for: Self.warmStartGrace)
                        guard !Task.isCancelled else { return }
                        bridge.startWithoutOutputCallbackIfPending()
                    }
                }
            } else {
                try stream.addRecordingOutput(recordingOutput)
                isOutputAttached = true
                try await Self.startWithTimeout(timeout: startTimeout, bridge: bridge) { [stream, bridge] in
                    try await stream.startCapture()
                    // startCapture() can return after the timeout already ran stop(); don't leave the stream live.
                    if bridge.isStopping { try? await stream.stopCapture() }
                }
            }
            startFilterRefreshObserverIfNeeded()
            startOwnWindowRefreshObserverIfNeeded()
        } catch {
            _ = await stop()
            throw error
        }
    }

    /// Rebuilds and reapplies the display `SCContentFilter` if Notification Center or Finder relaunches
    /// mid-recording with a new PID. Normal new banners from an already-running `com.apple.notificationcenterui`
    /// are excluded automatically by `excludingApplications`.
    private func startFilterRefreshObserverIfNeeded() {
        guard targetMode == .screen || targetMode == .area,
              captureFilterOptions.hideNotifications || captureFilterOptions.hideDesktopIcons else {
            return
        }
        filterRefreshTask?.cancel()
        var watchedBundleIDs: Set<String> = []
        if captureFilterOptions.hideNotifications {
            watchedBundleIDs.insert(RecordingCaptureFilterPlanner.notificationCenterBundleID)
        }
        if captureFilterOptions.hideDesktopIcons {
            watchedBundleIDs.insert(RecordingCaptureFilterPlanner.finderBundleID)
        }
        let displayID = targetDisplayID
        let options = captureFilterOptions
        filterRefreshTask = Task { [weak self] in
            let notifications = NSWorkspace.shared.notificationCenter.notifications(
                named: NSWorkspace.didLaunchApplicationNotification
            )
            for await notification in notifications {
                guard !Task.isCancelled, let self, !self.didStop else { break }
                let launched = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard let bundleID = launched?.bundleIdentifier, watchedBundleIDs.contains(bundleID) else {
                    continue
                }
                do {
                    if let updatedFilter = try await RecordingSourceResolver.rebuildDisplayFilter(
                        displayID: displayID,
                        options: options
                    ) {
                        try await self.stream.updateContentFilter(updatedFilter)
                    }
                } catch {
                    Self.logger.debug("Ignoring mid-recording filter refresh error: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    /// The display filter excepts MacSnap's normal windows by ID, so a Library, Editor, or Settings window
    /// opened mid-recording needs a filter rebuild to show up. Those windows become key when they open.
    private func startOwnWindowRefreshObserverIfNeeded() {
        guard targetMode == .screen || targetMode == .area else { return }
        ownWindowRefreshTask?.cancel()
        let displayID = targetDisplayID
        let options = captureFilterOptions
        ownWindowRefreshTask = Task { [weak self] in
            var knownWindowNumbers: Set<Int> = []
            for await notification in NotificationCenter.default.notifications(named: NSWindow.didBecomeKeyNotification) {
                guard !Task.isCancelled, let self, !self.didStop else { break }
                guard let window = notification.object as? NSWindow, window.level == .normal,
                      knownWindowNumbers.insert(window.windowNumber).inserted else { continue }
                do {
                    if let updatedFilter = try await RecordingSourceResolver.rebuildDisplayFilter(
                        displayID: displayID,
                        options: options
                    ) {
                        try await self.stream.updateContentFilter(updatedFilter)
                    }
                } catch {
                    Self.logger.debug("Ignoring own-window filter refresh error: \(error.localizedDescription, privacy: .public)")
                }
            }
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
        filterRefreshTask?.cancel()
        filterRefreshTask = nil
        ownWindowRefreshTask?.cancel()
        ownWindowRefreshTask = nil
        if let pauseTransition {
            _ = try? await pauseTransition.value
        }
        bridge.markStopping()
        // Let a warm-up that is still starting finish before stopCapture(), but only up to the start timeout:
        // if it hangs, stop anyway; `warmUp` stops the stream itself if its start ever returns.
        if let prepareTask {
            await Self.waitForWarmUp(prepareTask, atMost: startTimeout)
        }

        var stopError: Error?
        if !bridge.hasStreamStopped {
            do {
                try await stream.stopCapture()
            } catch {
                stopError = error
                Self.logger.error("SCStream stopCapture returned error: \(error.localizedDescription, privacy: .public)")
            }
        }

        // Stopping while paused: the last segment was already closed by pause().
        // A warm-up that never attached a recording output has no file to finish.
        if !isPaused, isOutputAttached {
            let effectiveFinishTimeout = bridge.currentSegmentIsLive ? finishTimeout : Self.unstartedFinishTimeout
            await bridge.waitForFinish(timeout: effectiveFinishTimeout)
        }

        do {
            try stream.removeStreamOutput(bridge, type: .screen)
        } catch {
            Self.logger.debug("Ignoring removeStreamOutput error after stop: \(error.localizedDescription, privacy: .public)")
        }

        var timing = bridge.currentTiming(recordedDuration: recordedDurationSeconds())
        var joinError: Error?
        var removeSegmentDirectory = true
        if segmentURLs.count > 1, !isDiscarding {
            let starts = [timing.firstVideoFramePTS ?? timing.fallbackStartHostTime] + bridge.laterSegmentFirstFramePTS
            do {
                let placements = try await Self.joinSegments(segmentURLs, into: outputURL)
                timing.segments = Self.timelineSegments(startHostTimes: starts, placements: placements, endedPaused: isPaused)
            } catch {
                Self.logger.error("Joining paused recording segments failed: \(error.localizedDescription, privacy: .public)")
                let kept = Self.keepUnjoinedSegments(Array(segmentURLs.dropFirst()), besideOutput: outputURL, segmentDirectory: segmentDirectory)
                joinError = kept.error
                removeSegmentDirectory = false
                // The file is the first part only; anything recorded later is not in it.
                if let firstStart = starts.first ?? nil, let firstDuration = closedSegmentDurations.first, firstDuration > 0 {
                    timing.segments = [RecordingTimelineSegment(startHostTime: firstStart, fileOffset: 0, duration: firstDuration)]
                }
            }
        }
        if removeSegmentDirectory, let segmentDirectory {
            try? FileManager.default.removeItem(at: segmentDirectory)
        }

        return RecordingSessionStopResult(
            timing: timing,
            error: bridge.terminalError ?? stopError ?? joinError
        )
    }

    /// Pairs each segment's first-frame host time with where its video landed in the joined file.
    /// Segments without frames or video are skipped; their file time is already in later placements.
    /// The last kept segment is open-ended only when the take was still recording at stop, so samples up
    /// to stop clamp to the end; after a take that ended paused, later samples fall outside and drop.
    nonisolated static func timelineSegments(
        startHostTimes: [Double?],
        placements: [JoinedSegmentPlacement?],
        endedPaused: Bool
    ) -> [RecordingTimelineSegment] {
        var segments: [RecordingTimelineSegment] = []
        var lastKeptIndex: Int?
        for (index, (start, placement)) in zip(startHostTimes, placements).enumerated() {
            guard let start, start.isFinite, let placement, placement.videoDuration > 0 else { continue }
            segments.append(RecordingTimelineSegment(
                startHostTime: start,
                fileOffset: placement.videoStart,
                duration: placement.videoDuration
            ))
            lastKeptIndex = index
        }
        // Only the final recording segment may run to stop; if it had no video, the kept tail stays closed.
        let lastRecordingSegmentKept = placements.count == startHostTimes.count
            && lastKeptIndex == placements.count - 1
        if !endedPaused, lastRecordingSegmentKept, let last = segments.popLast() {
            segments.append(RecordingTimelineSegment(startHostTime: last.startHostTime, fileOffset: last.fileOffset, duration: nil))
        }
        return segments
    }

    /// After a failed join, moves the later segments next to the recording as "<name> (part N).mp4" and
    /// deletes `segmentDirectory` only if every non-empty part moved; otherwise the folder stays and the
    /// error names it, so nothing recorded is lost.
    nonisolated static func keepUnjoinedSegments(
        _ laterSegments: [URL],
        besideOutput outputURL: URL,
        segmentDirectory: URL?
    ) -> (saved: [URL], error: ScreenRecordingSessionError) {
        let result = preserveUnjoinedSegments(laterSegments, besideOutput: outputURL)
        var keptFolder: String?
        if result.failed.isEmpty {
            if let segmentDirectory {
                try? FileManager.default.removeItem(at: segmentDirectory)
            }
        } else {
            keptFolder = (segmentDirectory ?? result.failed[0].deletingLastPathComponent()).path(percentEncoded: false)
        }
        return (result.saved, .segmentJoinFailed(savedParts: result.saved.map(\.lastPathComponent), keptFolder: keptFolder))
    }

    /// Moves non-empty segments next to the recording with unique "(part N)" names.
    nonisolated static func preserveUnjoinedSegments(_ laterSegments: [URL], besideOutput outputURL: URL) -> (saved: [URL], failed: [URL]) {
        let fileManager = FileManager.default
        let folder = outputURL.deletingLastPathComponent()
        let stem = outputURL.deletingPathExtension().lastPathComponent
        var saved: [URL] = []
        var failed: [URL] = []
        for url in laterSegments {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size > 0 else { continue }
            let part = saved.count + failed.count + 2
            var destination = folder.appending(path: "\(stem) (part \(part)).mp4")
            var attempt = 2
            while fileManager.fileExists(atPath: destination.path(percentEncoded: false)) {
                destination = folder.appending(path: "\(stem) (part \(part)) \(attempt).mp4")
                attempt += 1
            }
            do {
                try fileManager.moveItem(at: url, to: destination)
                saved.append(destination)
            } catch {
                failed.append(url)
                logger.error("Couldn’t keep unjoined segment \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return (saved, failed)
    }

    private func recordedDurationSeconds() -> Double? {
        let current = isPaused ? 0 : (Self.positiveSeconds(recordingOutput.recordedDuration) ?? 0)
        let total = completedSegmentsDuration + current
        return total > 0 ? total : nil
    }

    private nonisolated static func positiveSeconds(_ duration: CMTime) -> Double? {
        guard duration.isValid, !duration.isIndefinite, duration.seconds.isFinite, duration.seconds > 0 else {
            return nil
        }
        return duration.seconds
    }

    /// Concatenates segment files back to back (passthrough, no re-encode) and replaces `outputURL`
    /// with the result, so a paused take plays as one continuous file. Empty segments are skipped.
    /// Returns where each segment's video landed in the joined file (`nil` for a segment without video),
    /// computed from the same cursor the join uses, so the event mapping can't disagree with the file.
    @concurrent
    static func joinSegments(_ segmentURLs: [URL], into outputURL: URL) async throws -> [JoinedSegmentPlacement?] {
        let composition = AVMutableComposition()
        var compositionTracks: [String: AVMutableCompositionTrack] = [:]
        var cursor = CMTime.zero
        var placements: [JoinedSegmentPlacement?] = []

        for url in segmentURLs {
            let asset = AVURLAsset(url: url)
            guard let duration = try? await asset.load(.duration), positiveSeconds(duration) != nil else {
                placements.append(nil)
                continue
            }
            var placement: JoinedSegmentPlacement?
            let segmentRange = CMTimeRange(start: .zero, duration: duration)
            var indexByType: [AVMediaType: Int] = [:]
            for track in try await asset.load(.tracks) {
                let type = track.mediaType
                let index = indexByType[type, default: 0]
                indexByType[type] = index + 1
                let key = "\(type.rawValue)-\(index)"
                let compositionTrack = compositionTracks[key]
                    ?? composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
                guard let compositionTrack else { continue }
                compositionTracks[key] = compositionTrack
                let range = try await track.load(.timeRange).intersection(segmentRange)
                guard positiveSeconds(range.duration) != nil else { continue }
                if type == .video {
                    compositionTrack.preferredTransform = try await track.load(.preferredTransform)
                    if placement == nil {
                        // Video may start after the segment file's start (e.g. the file began at an audio
                        // sample). An empty edit still counts in `timeRange`, so use the first real edit.
                        let trackSegments = try await track.load(.segments)
                        let contentStart: CMTime? = if trackSegments.isEmpty {
                            range.start
                        } else if let firstEdit = trackSegments.first(where: { !$0.isEmpty })?.timeMapping.target.start {
                            max(firstEdit, range.start)
                        } else {
                            nil
                        }
                        if let contentStart {
                            let videoDuration = (range.end - contentStart).seconds
                            if videoDuration > 0 {
                                placement = JoinedSegmentPlacement(videoStart: (cursor + contentStart).seconds, videoDuration: videoDuration)
                            }
                        }
                    }
                }
                try compositionTrack.insertTimeRange(range, of: track, at: cursor + range.start)
            }
            placements.append(placement)
            cursor = cursor + duration
        }

        guard positiveSeconds(cursor) != nil,
              let exportSession = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw ScreenRecordingSessionError.segmentJoinFailed(savedParts: [], keptFolder: nil)
        }
        let fileManager = FileManager.default
        let joinedURL = outputURL.deletingLastPathComponent()
            .appending(path: ".\(outputURL.deletingPathExtension().lastPathComponent).joining.mp4")
        try? fileManager.removeItem(at: joinedURL)
        do {
            try await exportSession.export(to: joinedURL, as: .mp4)
            _ = try fileManager.replaceItemAt(outputURL, withItemAt: joinedURL)
        } catch {
            try? fileManager.removeItem(at: joinedURL)
            throw error
        }
        return placements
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
        /// First frame PTS of each segment after the first (`nil` until one arrives).
        var laterSegmentFirstFramePTS: [Double?] = []
        /// Frames at or after this host time belong to the segment added on the last resume.
        var pendingSegmentAddHostTime: Double?
        /// Segment being written now (0 = the first). Callbacks from older segments' outputs are ignored.
        var currentSegment = 0
        var currentSegmentDidStart = false
        /// True after `pause()` finished closing the current segment and before the next resume opens one.
        var isCurrentSegmentClosed = false
        var outputSegments: [ObjectIdentifier: Int] = [:]
        /// Frames before this host time are warm-up frames (stream started before the file was attached).
        var framesNotBeforeHostTime: Double?
        /// Host time `start()` was called (≈ the countdown's end) and whether the stream was warm, for timing logs.
        var startRequestedHostTime: Double?
        var startWasWarm = false
        var didLogFirstFrame = false
    }

    private static let logger = Logger(subsystem: "com.choiruladamm.macsnap", category: "recording")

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

    /// The stream is starting before the first recording output is attached: ignore its frames until `armFrames`.
    func holdFramesUntilArmed() {
        state.withLock { $0.framesNotBeforeHostTime = .infinity }
    }

    /// The first recording output is being attached now: frames from `hostTime` on belong to the take.
    func armFrames(atHostTime hostTime: Double) {
        state.withLock { $0.framesNotBeforeHostTime = hostTime }
    }

    func markStartRequested(atHostTime hostTime: Double, warm: Bool) {
        state.withLock { state in
            state.startRequestedHostTime = hostTime
            state.startWasWarm = warm
        }
    }

    /// Milliseconds from `start()` to now, for the timing logs; `nil` before `start()`.
    private func millisecondsSinceStartRequest(at hostTime: Double) -> (ms: Int, warm: Bool)? {
        state.withLock { state in
            state.startRequestedHostTime.map { (Int(((hostTime - $0) * 1000).rounded()), state.startWasWarm) }
        }
    }

    /// Warm start whose output never reported a start (still screen): count the attach as the start.
    func startWithoutOutputCallbackIfPending() {
        guard !hasStarted, !isStopping else { return }
        Self.logger.info("Recording output gave no start callback within the grace period; starting the take on attach")
        handleRecordingDidStart(segment: 0)
    }

    /// Resets per-segment state before a new `SCRecordingOutput` is added on resume. Returns the new
    /// segment's index for `registerOutput`.
    @discardableResult
    func prepareForNextSegment(addedAtHostTime hostTime: Double) -> Int {
        state.withLock { state in
            state.currentSegment += 1
            state.currentSegmentDidStart = false
            state.isCurrentSegmentClosed = false
            state.hasRecordingOutputFinished = false
            state.laterSegmentFirstFramePTS.append(nil)
            state.pendingSegmentAddHostTime = hostTime
            return state.currentSegment
        }
    }

    /// Reverts `prepareForNextSegment` if `addRecordingOutput` throws before the segment becomes active.
    func rollbackFailedNextSegment(output: ObjectIdentifier) {
        state.withLock { state in
            state.outputSegments.removeValue(forKey: output)
            state.pendingSegmentAddHostTime = nil
            state.isCurrentSegmentClosed = true
            if !state.laterSegmentFirstFramePTS.isEmpty {
                state.laterSegmentFirstFramePTS.removeLast()
            }
            if state.currentSegment > 0 {
                state.currentSegment -= 1
            }
        }
    }

    /// Ties an `SCRecordingOutput` to its segment so its delegate callbacks only affect that segment.
    func registerOutput(_ output: ObjectIdentifier, segment: Int) {
        state.withLock { $0.outputSegments[output] = segment }
    }

    /// Stops attributing arriving frames to a closing segment once `removeRecordingOutput` has been called.
    func clearPendingSegmentStart() {
        state.withLock { $0.pendingSegmentAddHostTime = nil }
    }

    /// Called after pause closed the current segment: no frame may start a segment until the next resume,
    /// and late delegate callbacks from the closed output are ignored while paused.
    func markSegmentClosed() {
        state.withLock { state in
            state.pendingSegmentAddHostTime = nil
            state.isCurrentSegmentClosed = true
        }
    }

    /// Whether the current segment started writing (its output reported start, or a frame arrived for it).
    var currentSegmentIsLive: Bool {
        state.withLock { state in
            guard !state.isCurrentSegmentClosed else { return false }
            if state.currentSegmentDidStart { return true }
            if let last = state.laterSegmentFirstFramePTS.last, state.currentSegment > 0 {
                return last != nil
            }
            return state.firstVideoFramePTS != nil
        }
    }

    private func segment(for output: SCRecordingOutput) -> Int? {
        state.withLock { $0.outputSegments[ObjectIdentifier(output)] }
    }

    var laterSegmentFirstFramePTS: [Double?] {
        state.withLock { $0.laterSegmentFirstFramePTS }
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
        handleVideoFrame(ptsSeconds: pts.seconds)
    }

    /// Records a complete screen frame's host-time PTS (first/last frame, and the first frame of a
    /// segment added on resume).
    func handleVideoFrame(ptsSeconds seconds: Double) {
        state.withLock { state in
            if let notBefore = state.framesNotBeforeHostTime, seconds < notBefore { return }
            if state.firstVideoFramePTS == nil {
                state.firstVideoFramePTS = seconds
                if !state.didLogFirstFrame, let requested = state.startRequestedHostTime {
                    state.didLogFirstFrame = true
                    let ms = Int(((seconds - requested) * 1000).rounded())
                    let warm = state.startWasWarm
                    Self.logger.info("First recorded frame \(ms, privacy: .public) ms after start request (warm: \(warm, privacy: .public))")
                }
            }
            if let addedAt = state.pendingSegmentAddHostTime, seconds >= addedAt,
               !state.laterSegmentFirstFramePTS.isEmpty {
                state.laterSegmentFirstFramePTS[state.laterSegmentFirstFramePTS.count - 1] = seconds
                state.pendingSegmentAddHostTime = nil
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
        guard let segment = segment(for: recordingOutput) else { return }
        if segment == 0, let timing = millisecondsSinceStartRequest(at: RecordingTimelineClock.currentHostTimeSeconds()) {
            Self.logger.info("Recording output started \(timing.ms, privacy: .public) ms after start request (warm: \(timing.warm, privacy: .public))")
        }
        handleRecordingDidStart(segment: segment)
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        guard let segment = segment(for: recordingOutput) else { return }
        handleRecordingDidFinish(segment: segment)
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        guard let segment = segment(for: recordingOutput) else { return }
        handleRecordingDidFail(error, segment: segment)
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        handleStreamDidStop(error)
    }

    // MARK: - Lifecycle Events (separated for unit testing)

    /// `segment` = the output's segment; `nil` means the current one. Late callbacks from an older
    /// or already-closed segment's output are ignored so they can't touch the active take.
    func handleRecordingDidStart(segment: Int? = nil) {
        let hostTime = RecordingTimelineClock.currentHostTimeSeconds()
        let continuation: CheckedContinuation<Void, Error>? = state.withLock { state in
            guard !state.isCurrentSegmentClosed,
                  segment.map({ $0 == state.currentSegment }) ?? true else { return nil }
            state.currentSegmentDidStart = true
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

    func handleRecordingDidFinish(segment: Int? = nil) {
        let continuation: CheckedContinuation<Void, Never>? = state.withLock { state in
            guard !state.isCurrentSegmentClosed,
                  segment.map({ $0 == state.currentSegment }) ?? true else { return nil }
            state.hasRecordingOutputFinished = true
            let pending = state.finishContinuation
            state.finishContinuation = nil
            return pending
        }
        continuation?.resume()
    }

    /// `SCRecordingOutput` itself failed, so it will not emit `recordingOutputDidFinishRecording`.
    func handleRecordingDidFail(_ error: Error, segment: Int? = nil) {
        let outcome: (
            startContinuation: CheckedContinuation<Void, Error>?,
            finishContinuation: CheckedContinuation<Void, Never>?,
            shouldNotifyUnexpected: Bool
        ) = state.withLock { state in
            // An older or already-closed segment's failure can't end the current take.
            guard !state.isCurrentSegmentClosed,
                  segment.map({ $0 == state.currentSegment }) ?? true else { return (nil, nil, false) }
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
