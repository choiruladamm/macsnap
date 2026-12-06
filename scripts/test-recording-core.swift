import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import Synchronization

// Standalone verification harness for F8a recording core and Library video integration.
// Run via: ./scripts/run-recording-core-tests.sh

nonisolated(unsafe) private var passedCount = 0
nonisolated(unsafe) private var failedCount = 0

private func check(_ condition: Bool, _ message: String, file: String = #fileID, line: Int = #line) {
    if condition {
        passedCount += 1
    } else {
        failedCount += 1
        print("FAIL [\(file):\(line)]: \(message)")
    }
}

private func checkApprox(
    _ lhs: Double,
    _ rhs: Double,
    tolerance: Double = 1e-6,
    _ message: String,
    file: String = #fileID,
    line: Int = #line
) {
    check(abs(lhs - rhs) <= tolerance, "\(message) (got \(lhs), expected \(rhs))", file: file, line: line)
}

// MARK: - Synthetic MP4 Generator (AVAssetWriter)

private func generateSyntheticMP4(at url: URL, width: Int, height: Int, fps: Int, frameCount: Int) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let videoSettings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
    ]
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
    input.expectsMediaDataInRealTime = false

    let sourceAttributes: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
    ]
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: input,
        sourcePixelBufferAttributes: sourceAttributes
    )

    guard writer.canAdd(input) else {
        throw NSError(domain: "SyntheticVideo", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot add video input"])
    }
    writer.add(input)
    guard writer.startWriting() else {
        throw writer.error ?? NSError(domain: "SyntheticVideo", code: 2)
    }
    writer.startSession(atSourceTime: .zero)

    guard let pool = adaptor.pixelBufferPool else {
        throw NSError(domain: "SyntheticVideo", code: 3, userInfo: [NSLocalizedDescriptionKey: "No pixel buffer pool"])
    }

    for frameIndex in 0..<frameCount {
        while !input.isReadyForMoreMediaData {
            try await Task.sleep(for: .milliseconds(5))
        }
        var pixelBufferOut: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOut)
        guard status == kCVReturnSuccess, let pixelBuffer = pixelBufferOut else {
            throw NSError(domain: "SyntheticVideo", code: 4)
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let buffer = baseAddress.assumingMemoryBound(to: UInt8.self)
            let shade = UInt8((frameIndex * 7) % 255)
            for y in 0..<height {
                let rowStart = y * bytesPerRow
                for x in 0..<width {
                    let offset = rowStart + x * 4
                    buffer[offset + 0] = shade
                    buffer[offset + 1] = 120
                    buffer[offset + 2] = 200
                    buffer[offset + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        let pts = CMTime(value: CMTimeValue(frameIndex), timescale: CMTimeScale(fps))
        guard adaptor.append(pixelBuffer, withPresentationTime: pts) else {
            throw writer.error ?? NSError(domain: "SyntheticVideo", code: 5)
        }
    }

    input.markAsFinished()
    let endTime = CMTime(value: CMTimeValue(frameCount), timescale: CMTimeScale(fps))
    writer.endSession(atSourceTime: endTime)
    await writer.finishWriting()
    if writer.status != .completed {
        throw writer.error ?? NSError(domain: "SyntheticVideo", code: 6)
    }
}

private func writeTinyPNG(at url: URL) throws {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: 16,
        height: 16,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "TinyPNG", code: 1)
    }
    ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
    guard let image = ctx.makeImage() else {
        throw NSError(domain: "TinyPNG", code: 2)
    }
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "TinyPNG", code: 3)
    }
    try data.write(to: url)
}

// MARK: - Test Suites

private func testEventLogSchemaAndPrivacy() throws {
    print("Running testEventLogSchemaAndPrivacy...")
    let initialGeometry = RecordingEventLog.SourceGeometrySnapshot(
        t: 0,
        sourceRect: RecordingEventLog.EventRect(x: 100, y: 200, width: 800, height: 600),
        displayBounds: RecordingEventLog.EventRect(x: 0, y: 0, width: 1440, height: 900),
        scaleFactor: 2.0
    )
    let movedGeometry = RecordingEventLog.SourceGeometrySnapshot(
        t: 2.5,
        sourceRect: RecordingEventLog.EventRect(x: 150, y: 220, width: 800, height: 600),
        displayBounds: RecordingEventLog.EventRect(x: 0, y: 0, width: 1440, height: 900),
        scaleFactor: 2.0
    )
    let createdAt = Date(timeIntervalSince1970: 1_796_500_000)
    let log = RecordingEventLog(
        createdAt: createdAt,
        videoFileName: "MacSnap Recording 2026-12-06 at 01.20.00.mp4",
        source: RecordingEventLog.SourceMetadata(
            mode: .window,
            displayID: 1,
            windowID: 42,
            windowTitle: "Notes",
            applicationName: "Notes",
            initialGeometry: initialGeometry
        ),
        video: RecordingEventLog.VideoMetadata(
            width: 1600,
            height: 1200,
            targetFrameRate: 60,
            duration: 5.0,
            scaleFactor: 2.0,
            showsSystemCursor: false
        ),
        audio: RecordingEventLog.AudioMetadata(
            systemAudioCaptured: true,
            microphoneRequested: true,
            microphoneCaptured: false
        ),
        keyTimingEnabled: true,
        cursorSamples: [
            RecordingEventLog.CursorSample(t: 0.0, x: 200.5, y: 300.25, inside: true),
            RecordingEventLog.CursorSample(t: 0.0167, x: 210.0, y: 310.0, inside: true),
            RecordingEventLog.CursorSample(t: 1.0, x: -12.0, y: 500.0, inside: false),
        ],
        events: [
            .mouseDown(t: 0.5, x: 400, y: 500, button: .left, clickCount: 1, inside: true),
            .mouseUp(t: 0.58, x: 400, y: 500, button: .left, inside: true),
            .mouseDown(t: 1.2, x: 600, y: 700, button: .right, clickCount: 1, inside: true),
            .mouseUp(t: 1.25, x: 600, y: 700, button: .right, inside: true),
            .scroll(t: 2.0, x: 500, y: 500, deltaX: 0, deltaY: -18.5, isPrecise: true, inside: true),
            .keyDown(t: 3.125),
        ],
        geometryUpdates: [initialGeometry, movedGeometry]
    )

    let encoded = try log.encodeJSON()
    let decoded = try RecordingEventLog.decodeJSON(encoded)
    check(decoded == log, "RecordingEventLog round-trip equality failed")
    check(decoded.schemaVersion == 1, "Expected schemaVersion == 1")
    check(decoded.video.showsSystemCursor == false, "Expected showsSystemCursor == false")

    let jsonObject = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
    let rawEvents = jsonObject?["events"] as? [[String: Any]] ?? []
    let keyEvents = rawEvents.filter { ($0["type"] as? String) == "keyDown" }
    check(keyEvents.count == 1, "Expected 1 keyDown event in JSON")
    if let keyObj = keyEvents.first {
        check(Set(keyObj.keys) == ["type", "t"], "keyDown event must ONLY contain 'type' and 't' keys, got: \(keyObj.keys)")
    }
}

private func testEventLogSchemaVersionValidation() throws {
    print("Running testEventLogSchemaVersionValidation...")

    let futureVersionJSON = Data(#"{"schemaVersion": 99}"#.utf8)
    do {
        _ = try RecordingEventLog.decodeJSON(futureVersionJSON)
        check(false, "Decoding schemaVersion 99 must throw RecordingEventLogError.unsupportedSchemaVersion")
    } catch let error as RecordingEventLogError {
        check(
            error == .unsupportedSchemaVersion(found: 99, maxSupported: RecordingEventLog.currentSchemaVersion),
            "Unexpected RecordingEventLogError for schemaVersion 99: \(error)"
        )
    } catch {
        check(false, "Expected RecordingEventLogError for schemaVersion 99, got: \(error)")
    }

    let zeroVersionJSON = Data(#"{"schemaVersion": 0}"#.utf8)
    do {
        _ = try RecordingEventLog.decodeJSON(zeroVersionJSON)
        check(false, "Decoding schemaVersion 0 must throw RecordingEventLogError.unsupportedSchemaVersion")
    } catch let error as RecordingEventLogError {
        check(
            error == .unsupportedSchemaVersion(found: 0, maxSupported: RecordingEventLog.currentSchemaVersion),
            "Unexpected RecordingEventLogError for schemaVersion 0: \(error)"
        )
    } catch {
        check(false, "Expected RecordingEventLogError for schemaVersion 0, got: \(error)")
    }

    let initialGeometry = RecordingEventLog.SourceGeometrySnapshot(
        t: 0,
        sourceRect: .init(x: 0, y: 0, width: 640, height: 360),
        displayBounds: .init(x: 0, y: 0, width: 1440, height: 900),
        scaleFactor: 2.0
    )
    let validLog = RecordingEventLog(
        createdAt: Date(timeIntervalSince1970: 1_796_500_000),
        videoFileName: "MacSnap Recording 2026-12-06 at 01.20.00.mp4",
        source: .init(mode: .screen, displayID: 1, windowID: nil, windowTitle: nil, applicationName: nil, initialGeometry: initialGeometry),
        video: .init(width: 1280, height: 720, targetFrameRate: 60, duration: 1.0, scaleFactor: 2.0, showsSystemCursor: false),
        audio: .init(systemAudioCaptured: false, microphoneRequested: false, microphoneCaptured: false),
        keyTimingEnabled: false,
        cursorSamples: [],
        events: [],
        geometryUpdates: [initialGeometry]
    )
    let validData = try validLog.encodeJSON()
    let tamperedString = String(decoding: validData, as: UTF8.self)
        .replacing(#""schemaVersion" : 1"#, with: #""schemaVersion" : 99"#)
    do {
        _ = try RecordingEventLog.decodeJSON(Data(tamperedString.utf8))
        check(false, "Full payload with schemaVersion 99 must be rejected")
    } catch let error as RecordingEventLogError {
        check(
            error == .unsupportedSchemaVersion(found: 99, maxSupported: RecordingEventLog.currentSchemaVersion),
            "Unexpected error for tampered v99 payload: \(error)"
        )
    } catch {
        check(false, "Expected RecordingEventLogError for tampered payload, got: \(error)")
    }
}

private func testSessionBridgeA3AndA4() async {
    print("Running testSessionBridgeA3AndA4...")

    // A4: waitForStart times out with ScreenRecordingSessionError.startTimedOut when no frames arrive
    let timeoutBridge = ScreenRecordingSessionBridge(onUnexpectedFailure: { _ in })
    do {
        try await timeoutBridge.waitForStart(timeout: .milliseconds(50))
        check(false, "waitForStart must throw startTimedOut when recording never starts")
    } catch let error as ScreenRecordingSessionError {
        check(error == .startTimedOut, "Expected startTimedOut, got \(error)")
    } catch {
        check(false, "Expected ScreenRecordingSessionError.startTimedOut, got \(error)")
    }

    // A4: waitForStart responds immediately to Task cancellation
    let cancelBridge = ScreenRecordingSessionBridge(onUnexpectedFailure: { _ in })
    let startWaitTask = Task {
        try await cancelBridge.waitForStart(timeout: .seconds(5))
    }
    try? await Task.sleep(for: .milliseconds(25))
    startWaitTask.cancel()
    do {
        try await startWaitTask.value
        check(false, "Cancelled waitForStart must throw CancellationError")
    } catch is CancellationError {
        check(true, "Cancelled waitForStart threw CancellationError")
    } catch {
        check(false, "Expected CancellationError on cancel, got \(error)")
    }

    // A3: stream(_:didStopWithError:) must NOT satisfy waitForFinish before recordingOutputDidFinishRecording
    let unexpectedCount = Mutex<Int>(0)
    let a3Bridge = ScreenRecordingSessionBridge { _ in
        unexpectedCount.withLock { $0 += 1 }
    }
    a3Bridge.handleRecordingDidStart()
    a3Bridge.handleStreamDidStop(NSError(domain: "DisplayRemoved", code: -3808))

    check(unexpectedCount.withLock { $0 } == 1, "Stream stop while active must notify unexpected failure once")
    check(a3Bridge.hasStreamStopped, "Bridge must record hasStreamStopped == true")
    check(!a3Bridge.hasRecordingOutputFinished, "Stream stop must NOT mark recording output finished yet")

    let didReturnFromWait = Mutex<Bool>(false)
    let finishWaitTask = Task {
        await a3Bridge.waitForFinish(timeout: .seconds(2))
        didReturnFromWait.withLock { $0 = true }
    }
    try? await Task.sleep(for: .milliseconds(45))
    check(!didReturnFromWait.withLock { $0 }, "waitForFinish must stay pending until recordingOutputDidFinishRecording fires")

    a3Bridge.handleRecordingDidFinish()
    await finishWaitTask.value
    check(didReturnFromWait.withLock { $0 }, "waitForFinish must complete once recordingOutputDidFinishRecording fires")
    check(a3Bridge.hasRecordingOutputFinished, "Bridge must mark hasRecordingOutputFinished == true after finish callback")

    // A3: waitForFinish falls back to timeout if recordingOutputDidFinishRecording never arrives
    let stalledBridge = ScreenRecordingSessionBridge(onUnexpectedFailure: { _ in })
    stalledBridge.handleRecordingDidStart()
    stalledBridge.handleStreamDidStop(NSError(domain: "DisplayRemoved", code: -3808))
    let clock = ContinuousClock()
    let waitStart = clock.now
    await stalledBridge.waitForFinish(timeout: .milliseconds(60))
    let waitElapsed = waitStart.duration(to: clock.now)
    check(waitElapsed >= .milliseconds(45) && waitElapsed < .seconds(1), "waitForFinish timeout should resolve promptly after ~60ms, got \(waitElapsed)")
    check(!stalledBridge.hasRecordingOutputFinished, "Timeout must not claim recordingOutputDidFinishRecording fired")

    // A3: recordingOutput(_:didFailWithError:) immediately completes finish wait
    let outputFailBridge = ScreenRecordingSessionBridge(onUnexpectedFailure: { _ in })
    outputFailBridge.handleRecordingDidStart()
    outputFailBridge.handleRecordingDidFail(NSError(domain: "WriterFailed", code: 42))
    check(outputFailBridge.hasRecordingOutputFinished, "Recording output failure marks output finished")
    await outputFailBridge.waitForFinish(timeout: .seconds(2))
    check(true, "waitForFinish returned immediately after recording output failure")
}

private final class StubRecordingSession: RecordingSession {
    var startCallCount = 0
    var stopCallCount = 0
    let onStart: () async throws -> Void
    let onStop: () async -> RecordingSessionStopResult

    init(
        onStart: @escaping () async throws -> Void,
        onStop: @escaping () async -> RecordingSessionStopResult
    ) {
        self.onStart = onStart
        self.onStop = onStop
    }

    func start() async throws {
        startCallCount += 1
        try await onStart()
    }

    func stop() async -> RecordingSessionStopResult {
        stopCallCount += 1
        return await onStop()
    }
}

private func makeStubTarget(mode: RecordingSourceMode = .screen) -> RecordingSourceTarget {
    let initialGeometry = RecordingEventLog.SourceGeometrySnapshot(
        t: 0,
        sourceRect: .init(x: 0, y: 0, width: 640, height: 360),
        displayBounds: .init(x: 0, y: 0, width: 1440, height: 900),
        scaleFactor: 2.0
    )
    return RecordingSourceTarget(
        mode: mode,
        filter: SCContentFilter(),
        sourceMetadata: .init(
            mode: mode,
            displayID: 1,
            windowID: nil,
            windowTitle: nil,
            applicationName: nil,
            initialGeometry: initialGeometry
        ),
        streamSourceRect: nil,
        videoWidth: 640,
        videoHeight: 360,
        scaleFactor: 2.0,
        primaryDisplayHeight: 900,
        initialSourceFrameCG: CGRect(x: 0, y: 0, width: 640, height: 360),
        displayBoundsCG: CGRect(x: 0, y: 0, width: 1440, height: 900),
        overlayAnchorRectAppKit: CGRect(x: 0, y: 0, width: 640, height: 360),
        trackedWindowID: nil
    )
}

private func testCoordinatorA1A2A4StateMachine() async throws {
    print("Running testCoordinatorA1A2A4StateMachine...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-coordinator-test-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    // --- A2a: stop() during microphone permission prompt cancels start attempt cleanly ---
    do {
        var micContinuation: CheckedContinuation<Bool, Never>?
        var micEntered = false
        var sessionCreatedCount = 0
        var postedNotifications: [(String, String)] = []

        let deps = RecordingCoordinator.Dependencies(
            hasScreenPermission: { true },
            requestScreenPermission: {},
            selectTarget: { mode in makeStubTarget(mode: mode) },
            recordSystemAudio: { false },
            recordMicrophone: { true },
            requestMicrophoneAccess: {
                await withCheckedContinuation { continuation in
                    micEntered = true
                    micContinuation = continuation
                }
            },
            isCountdownEnabled: { false },
            recordingFrameRate: { .fps30 },
            showCaptureNotification: { false },
            prepareSaveFolder: { tempDir },
            makeSession: { _, _, _, _, _, _ in
                sessionCreatedCount += 1
                return StubRecordingSession(
                    onStart: {},
                    onStop: { RecordingSessionStopResult(timing: .init(firstVideoFramePTS: nil, fallbackStartHostTime: nil, lastVideoFramePTS: nil, recordedDuration: nil)) }
                )
            },
            startEventMonitor: { _, _, _ in .init(stop: {}, isKeyTimingEnabled: { false }) },
            postNotification: { title, body in postedNotifications.append((title, body)) }
        )

        let coordinator = RecordingCoordinator(dependencies: deps)
        let startTask = Task { await coordinator.start(.screen) }
        while !micEntered {
            await Task.yield()
        }
        check(coordinator.state == .starting(.screen), "A2a: state should be .starting during mic permission prompt")

        await coordinator.stop()
        check(coordinator.state == .idle, "A2a: stop during mic prompt should immediately return to .idle")

        micContinuation?.resume(returning: true)
        await startTask.value

        check(coordinator.state == .idle, "A2a: state must remain .idle after mic prompt resolves")
        check(sessionCreatedCount == 0, "A2a: session must not be created after stop during mic prompt")
        check(postedNotifications.isEmpty, "A2a: no error notifications expected on user cancel")
    }

    // --- A2b: stop() during session.start() cancels start, stops session, deletes partial file ---
    do {
        var capturedVideoURL: URL?
        var sessionStartEntered = false
        var sessionCreatedCount = 0
        var monitorStopped = false
        var createdSession: StubRecordingSession?
        var postedNotifications: [(String, String)] = []

        let deps = RecordingCoordinator.Dependencies(
            hasScreenPermission: { true },
            requestScreenPermission: {},
            selectTarget: { mode in makeStubTarget(mode: mode) },
            recordSystemAudio: { false },
            recordMicrophone: { false },
            requestMicrophoneAccess: { false },
            isCountdownEnabled: { false },
            recordingFrameRate: { .fps30 },
            showCaptureNotification: { false },
            prepareSaveFolder: { tempDir },
            makeSession: { _, outputURL, _, _, _, _ in
                sessionCreatedCount += 1
                capturedVideoURL = outputURL
                let bridge = ScreenRecordingSessionBridge(onUnexpectedFailure: { _ in })
                let session = StubRecordingSession(
                    onStart: {
                        try Data("partial".utf8).write(to: outputURL)
                        sessionStartEntered = true
                        try await bridge.waitForStart(timeout: .seconds(5))
                    },
                    onStop: {
                        RecordingSessionStopResult(timing: .init(firstVideoFramePTS: nil, fallbackStartHostTime: nil, lastVideoFramePTS: nil, recordedDuration: nil))
                    }
                )
                createdSession = session
                return session
            },
            startEventMonitor: { _, _, _ in
                .init(stop: { monitorStopped = true }, isKeyTimingEnabled: { false })
            },
            postNotification: { title, body in postedNotifications.append((title, body)) }
        )

        let coordinator = RecordingCoordinator(dependencies: deps)
        let startTask = Task { await coordinator.start(.screen) }
        while !sessionStartEntered {
            await Task.yield()
        }

        check(coordinator.state == .starting(.screen), "A2b: state must be .starting while awaiting session.start()")
        check(coordinator.activeRecordingURL == capturedVideoURL, "A2b: activeRecordingURL must be set while starting")

        // Second start hotkey while starting must be ignored
        await coordinator.start(.screen)
        check(sessionCreatedCount == 1, "A2b: second start() while .starting must not create a second session")

        await coordinator.stop()
        await startTask.value

        check(coordinator.state == .idle, "A2b: coordinator must be .idle after stop during starting")
        check(createdSession?.stopCallCount == 1, "A2b: session.stop() must be called to tear down stream")
        check(monitorStopped, "A2b: event monitor must be stopped")
        check(coordinator.activeRecordingURL == nil, "A2b: activeRecordingURL must be cleared")
        if let url = capturedVideoURL {
            check(!fm.fileExists(atPath: url.path(percentEncoded: false)), "A2b: partial file must be deleted")
        }
        check(postedNotifications.isEmpty, "A2b: cancelled start must not post an error notification")
    }

    // --- A2c: stop() while session.start() returns normally (non-cooperative start race) ---
    do {
        var capturedVideoURL: URL?
        var sessionStartEntered = false
        var startContinuation: CheckedContinuation<Void, Never>?
        var monitorStopped = false
        var createdSession: StubRecordingSession?
        var postedNotifications: [(String, String)] = []

        let deps = RecordingCoordinator.Dependencies(
            hasScreenPermission: { true },
            requestScreenPermission: {},
            selectTarget: { mode in makeStubTarget(mode: mode) },
            recordSystemAudio: { false },
            recordMicrophone: { false },
            requestMicrophoneAccess: { false },
            isCountdownEnabled: { false },
            recordingFrameRate: { .fps30 },
            showCaptureNotification: { false },
            prepareSaveFolder: { tempDir },
            makeSession: { _, outputURL, _, _, _, _ in
                capturedVideoURL = outputURL
                let session = StubRecordingSession(
                    onStart: {
                        try Data("partial-race".utf8).write(to: outputURL)
                        sessionStartEntered = true
                        await withCheckedContinuation { continuation in
                            startContinuation = continuation
                        }
                    },
                    onStop: {
                        RecordingSessionStopResult(timing: .init(firstVideoFramePTS: nil, fallbackStartHostTime: nil, lastVideoFramePTS: nil, recordedDuration: nil))
                    }
                )
                createdSession = session
                return session
            },
            startEventMonitor: { _, _, _ in
                .init(stop: { monitorStopped = true }, isKeyTimingEnabled: { false })
            },
            postNotification: { title, body in postedNotifications.append((title, body)) }
        )

        let coordinator = RecordingCoordinator(dependencies: deps)
        let startTask = Task { await coordinator.start(.screen) }
        while !sessionStartEntered {
            await Task.yield()
        }

        let stopTask = Task { await coordinator.stop() }
        while coordinator.state != .stopping {
            await Task.yield()
        }
        // Release session.start() returning normally after stop() already cancelled the attempt
        startContinuation?.resume()

        await stopTask.value
        await startTask.value

        check(coordinator.state == .idle, "A2c: non-cooperative session.start() must not transition to .recording after stop()")
        check(createdSession?.stopCallCount == 1, "A2c: session.stop() must still be called when attempt was cancelled")
        check(monitorStopped, "A2c: event monitor must be stopped")
        check(coordinator.activeRecordingURL == nil, "A2c: activeRecordingURL must be cleared")
        if let url = capturedVideoURL {
            check(!fm.fileExists(atPath: url.path(percentEncoded: false)), "A2c: partial file must be deleted")
        }
        check(postedNotifications.isEmpty, "A2c: no error notification expected after user cancel")
    }

    // --- A4: coordinator handles start timeout, stops session, deletes partial file, surfaces error ---
    do {
        var capturedVideoURL: URL?
        var monitorStopped = false
        var createdSession: StubRecordingSession?
        var postedNotifications: [(String, String)] = []

        let deps = RecordingCoordinator.Dependencies(
            hasScreenPermission: { true },
            requestScreenPermission: {},
            selectTarget: { mode in makeStubTarget(mode: mode) },
            recordSystemAudio: { false },
            recordMicrophone: { false },
            requestMicrophoneAccess: { false },
            isCountdownEnabled: { false },
            recordingFrameRate: { .fps30 },
            showCaptureNotification: { false },
            prepareSaveFolder: { tempDir },
            makeSession: { _, outputURL, _, _, _, _ in
                capturedVideoURL = outputURL
                let bridge = ScreenRecordingSessionBridge(onUnexpectedFailure: { _ in })
                let session = StubRecordingSession(
                    onStart: {
                        try Data("no-frames".utf8).write(to: outputURL)
                        try await bridge.waitForStart(timeout: .milliseconds(50))
                    },
                    onStop: {
                        RecordingSessionStopResult(timing: .init(firstVideoFramePTS: nil, fallbackStartHostTime: nil, lastVideoFramePTS: nil, recordedDuration: nil))
                    }
                )
                createdSession = session
                return session
            },
            startEventMonitor: { _, _, _ in
                .init(stop: { monitorStopped = true }, isKeyTimingEnabled: { false })
            },
            postNotification: { title, body in postedNotifications.append((title, body)) }
        )

        let coordinator = RecordingCoordinator(dependencies: deps)
        await coordinator.start(.screen)

        check(coordinator.state == .idle, "A4: state must return to .idle on start timeout")
        check((createdSession?.stopCallCount ?? 0) >= 1, "A4: session.stop() must be invoked on start timeout")
        check(monitorStopped, "A4: event monitor must be stopped on start timeout")
        check(coordinator.activeRecordingURL == nil, "A4: activeRecordingURL must be cleared on start timeout")
        if let url = capturedVideoURL {
            check(!fm.fileExists(atPath: url.path(percentEncoded: false)), "A4: partial file must be deleted on start timeout")
        }
        check(postedNotifications.count == 1, "A4: timeout must surface user-facing error notification")
        if let first = postedNotifications.first {
            check(first.0 == "Recording couldn’t start", "A4: unexpected error title: \(first.0)")
            check(first.1.localizedStandardContains("frames"), "A4: error body should mention missing frames: \(first.1)")
        }
    }

    // --- A1: finishForTermination finalizes recording + writes events.json, and enforces timeout when stalled ---
    do {
        var capturedVideoURL: URL?
        var createdSession: StubRecordingSession?

        let deps = RecordingCoordinator.Dependencies(
            hasScreenPermission: { true },
            requestScreenPermission: {},
            selectTarget: { mode in makeStubTarget(mode: mode) },
            recordSystemAudio: { false },
            recordMicrophone: { false },
            requestMicrophoneAccess: { false },
            isCountdownEnabled: { false },
            recordingFrameRate: { .fps30 },
            showCaptureNotification: { false },
            prepareSaveFolder: { tempDir },
            makeSession: { _, outputURL, _, _, _, _ in
                capturedVideoURL = outputURL
                let session = StubRecordingSession(
                    onStart: {},
                    onStop: {
                        try? await generateSyntheticMP4(at: outputURL, width: 320, height: 180, fps: 30, frameCount: 15)
                        return RecordingSessionStopResult(
                            timing: .init(
                                firstVideoFramePTS: 100.0,
                                fallbackStartHostTime: 100.0,
                                lastVideoFramePTS: 100.5,
                                recordedDuration: 0.5
                            )
                        )
                    }
                )
                createdSession = session
                return session
            },
            startEventMonitor: { _, _, _ in .init(stop: {}, isKeyTimingEnabled: { false }) },
            postNotification: { _, _ in }
        )

        let coordinator = RecordingCoordinator(dependencies: deps)
        await coordinator.start(.screen)
        check(coordinator.state.isRecording, "A1: coordinator should enter .recording state")
        check(coordinator.needsAsyncTerminationCleanup, "A1: active recording requires async termination cleanup")

        await coordinator.finishForTermination(timeout: .seconds(3))

        check(coordinator.state == .idle, "A1: coordinator must reach .idle after graceful termination")
        check(createdSession?.stopCallCount == 1, "A1: session.stop() must be called during termination")
        check(coordinator.activeRecordingURL == nil, "A1: activeRecordingURL must be cleared after termination")
        if let videoURL = capturedVideoURL {
            let sidecarURL = RecordingFileNaming.eventsSidecarURL(for: videoURL)
            check(fm.fileExists(atPath: videoURL.path(percentEncoded: false)), "A1: finalized .mp4 should exist")
            check(fm.fileExists(atPath: sidecarURL.path(percentEncoded: false)), "A1: .events.json sidecar must be written on termination")
            if let data = try? Data(contentsOf: sidecarURL),
               let decoded = try? RecordingEventLog.decodeJSON(data) {
                check(decoded.schemaVersion == 1, "A1: sidecar schemaVersion should be 1")
                check(decoded.videoFileName == videoURL.lastPathComponent, "A1: sidecar should reference finalized mp4")
            } else {
                check(false, "A1: written .events.json sidecar should decode cleanly")
            }
        }
    }

    do {
        var releaseStop: CheckedContinuation<Void, Never>?
        let deps = RecordingCoordinator.Dependencies(
            hasScreenPermission: { true },
            requestScreenPermission: {},
            selectTarget: { mode in makeStubTarget(mode: mode) },
            recordSystemAudio: { false },
            recordMicrophone: { false },
            requestMicrophoneAccess: { false },
            isCountdownEnabled: { false },
            recordingFrameRate: { .fps30 },
            showCaptureNotification: { false },
            prepareSaveFolder: { tempDir },
            makeSession: { _, _, _, _, _, _ in
                StubRecordingSession(
                    onStart: {},
                    onStop: {
                        await withCheckedContinuation { continuation in
                            releaseStop = continuation
                        }
                        return RecordingSessionStopResult(timing: .init(firstVideoFramePTS: nil, fallbackStartHostTime: nil, lastVideoFramePTS: nil, recordedDuration: nil))
                    }
                )
            },
            startEventMonitor: { _, _, _ in .init(stop: {}, isKeyTimingEnabled: { false }) },
            postNotification: { _, _ in }
        )

        let coordinator = RecordingCoordinator(dependencies: deps)
        await coordinator.start(.screen)
        let clock = ContinuousClock()
        let startInstant = clock.now
        await coordinator.finishForTermination(timeout: .milliseconds(80))
        let elapsed = startInstant.duration(to: clock.now)
        check(elapsed >= .milliseconds(60) && elapsed < .seconds(1), "A1: stalled termination must return at timeout (~80ms), got \(elapsed)")
        releaseStop?.resume()
        coordinator.stopImmediatelyForTermination()
    }
}

private func testCoordinateMapping() {
    print("Running testCoordinateMapping...")

    let primaryMapper = RecordingCoordinateMapper(
        primaryDisplayHeight: 900,
        sourceFrameCG: CGRect(x: 0, y: 0, width: 1440, height: 900),
        videoWidth: 2880,
        videoHeight: 1800
    )
    let topLeft = primaryMapper.mapAppKitPoint(CGPoint(x: 0, y: 900))
    checkApprox(topLeft.x, 0, "Retina primary top-left X")
    checkApprox(topLeft.y, 0, "Retina primary top-left Y")
    check(topLeft.insideFrame, "Retina primary top-left inside")

    let center = primaryMapper.mapAppKitPoint(CGPoint(x: 720, y: 450))
    checkApprox(center.x, 1440, "Retina primary center X")
    checkApprox(center.y, 900, "Retina primary center Y")
    check(center.insideFrame, "Retina primary center inside")

    let bottomRight = primaryMapper.mapAppKitPoint(CGPoint(x: 1440, y: 0))
    checkApprox(bottomRight.x, 2880, "Retina primary bottom-right X")
    checkApprox(bottomRight.y, 1800, "Retina primary bottom-right Y")
    check(bottomRight.insideFrame, "Retina primary bottom-right inside")

    let outside = primaryMapper.mapAppKitPoint(CGPoint(x: -5, y: 450))
    check(!outside.insideFrame, "Point left of primary must be outsideFrame")

    // Multi-display: secondary 1920x1080 @ 1x to the right of primary (1440x900), top-aligned
    let rightDisplayMapper = RecordingCoordinateMapper(
        primaryDisplayHeight: 900,
        sourceFrameCG: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
        videoWidth: 1920,
        videoHeight: 1080
    )
    let secTopLeft = rightDisplayMapper.mapAppKitPoint(CGPoint(x: 1440, y: 900))
    checkApprox(secTopLeft.x, 0, "Secondary right display top-left X")
    checkApprox(secTopLeft.y, 0, "Secondary right display top-left Y")
    check(secTopLeft.insideFrame, "Secondary right display top-left inside")

    let secBottomRight = rightDisplayMapper.mapAppKitPoint(CGPoint(x: 3360, y: -180))
    checkApprox(secBottomRight.x, 1920, "Secondary right display bottom-right X")
    checkApprox(secBottomRight.y, 1080, "Secondary right display bottom-right Y")
    check(secBottomRight.insideFrame, "Secondary right display bottom-right inside")

    // Multi-display: secondary 1920x1080 @ 2x above primary (1440x900), left-aligned
    let aboveDisplayMapper = RecordingCoordinateMapper(
        primaryDisplayHeight: 900,
        sourceFrameCG: CGRect(x: 0, y: -1080, width: 1920, height: 1080),
        videoWidth: 3840,
        videoHeight: 2160
    )
    let aboveCenter = aboveDisplayMapper.mapAppKitPoint(CGPoint(x: 960, y: 1440))
    checkApprox(aboveCenter.x, 1920, "Secondary above display center X")
    checkApprox(aboveCenter.y, 1080, "Secondary above display center Y")
    check(aboveCenter.insideFrame, "Secondary above display center inside")

    // Area offset on secondary display + displayLocalSourceRect clamping
    let areaCG = RecordingCoordinateMapper.cgRect(
        fromAppKitRect: CGRect(x: 1640, y: 200, width: 500, height: 400),
        primaryDisplayHeight: 900
    )
    checkApprox(Double(areaCG.origin.x), 1640, "Area CG X")
    checkApprox(Double(areaCG.origin.y), 300, "Area CG Y")
    let localSourceRect = RecordingCoordinateMapper.displayLocalSourceRect(
        forAreaCG: areaCG,
        inDisplayFrameCG: CGRect(x: 1440, y: 0, width: 1920, height: 1080)
    )
    checkApprox(Double(localSourceRect.origin.x), 200, "Display-local sourceRect X")
    checkApprox(Double(localSourceRect.origin.y), 300, "Display-local sourceRect Y")
    checkApprox(Double(localSourceRect.width), 500, "Display-local sourceRect width")
    checkApprox(Double(localSourceRect.height), 400, "Display-local sourceRect height")

    let areaMapper = RecordingCoordinateMapper(
        primaryDisplayHeight: 900,
        sourceFrameCG: areaCG,
        videoWidth: 1000,
        videoHeight: 800
    )
    let areaClick = areaMapper.mapAppKitPoint(CGPoint(x: 1740, y: 500))
    checkApprox(areaClick.x, 200, "Area click pixel X")
    checkApprox(areaClick.y, 200, "Area click pixel Y")
    check(areaClick.insideFrame, "Area click inside")

    // Window move mid-recording
    var windowMapper = RecordingCoordinateMapper(
        primaryDisplayHeight: 900,
        sourceFrameCG: CGRect(x: 100, y: 100, width: 400, height: 300),
        videoWidth: 800,
        videoHeight: 600
    )
    windowMapper.sourceFrameCG = CGRect(x: 300, y: 200, width: 400, height: 300)
    let movedClick = windowMapper.mapAppKitPoint(CGPoint(x: 400, y: 600))
    checkApprox(movedClick.x, 200, "Moved window click X")
    checkApprox(movedClick.y, 200, "Moved window click Y")
    check(movedClick.insideFrame, "Moved window click inside")

    // Even pixel dimensions
    let odd1x = RecordingCoordinateMapper.evenPixelDimensions(forPointSize: CGSize(width: 333, height: 201), scaleFactor: 1.0)
    check(odd1x.width == 332 && odd1x.height == 200, "Expected even rounding 332x200, got \(odd1x)")
    let tiny = RecordingCoordinateMapper.evenPixelDimensions(forPointSize: CGSize(width: 1, height: 1), scaleFactor: 1.0)
    check(tiny.width == 2 && tiny.height == 2, "Expected min even 2x2, got \(tiny)")
}

private func testTimestampAlignmentAndWriter() {
    print("Running testTimestampAlignmentAndWriter...")

    var clock = RecordingTimelineClock()
    clock.setFallbackStart(hostTime: 100.0)
    checkApprox(clock.resolvedAnchorHostTime ?? -1, 100.0, "Fallback anchor used before video frame")

    clock.recordVideoFrame(ptsSeconds: 100.12)
    clock.recordVideoFrame(ptsSeconds: 103.62)
    checkApprox(clock.resolvedAnchorHostTime ?? -1, 100.12, "First video frame PTS overrides fallback anchor")
    checkApprox(clock.videoTime(forHostTime: 101.12) ?? -1, 1.0, "Video time alignment")
    check(clock.videoTime(forHostTime: 99.5, dropBeforeAnchor: true) == nil, "Drop pre-anchor timestamp")
    checkApprox(clock.videoTime(forHostTime: 99.5, dropBeforeAnchor: false) ?? -1, 0.0, "Clamp pre-anchor timestamp")
    checkApprox(clock.resolvedDuration(encodedDuration: 3.55, stopHostTime: 104.0), 3.55, "Prefer encoded duration")
    checkApprox(clock.resolvedDuration(encodedDuration: nil, stopHostTime: 104.12), 4.0, "Fallback duration from host time")

    let writer = RecordingEventLogWriter()
    writer.setFallbackStart(hostTime: 500.0)
    writer.recordVideoFrame(ptsSeconds: 500.10)

    writer.appendCursorSample(hostTime: 499.90, mappedPoint: .init(x: 1, y: 1, insideFrame: true))
    writer.appendCursorSample(hostTime: 500.08, mappedPoint: .init(x: 10, y: 20, insideFrame: true))
    writer.appendMouseDown(hostTime: 501.60, mappedPoint: .init(x: 500, y: 400, insideFrame: true), button: .left, clickCount: 2)
    writer.appendMouseUp(hostTime: 501.68, mappedPoint: .init(x: 500, y: 400, insideFrame: true), button: .left)
    writer.appendKeyDownTiming(hostTime: 502.10)
    writer.appendGeometryUpdate(
        hostTime: 501.0,
        sourceRectCG: CGRect(x: 0, y: 0, width: 1000, height: 600),
        displayBoundsCG: CGRect(x: 0, y: 0, width: 1440, height: 900),
        scaleFactor: 2.0
    )
    writer.appendGeometryUpdate(
        hostTime: 502.5,
        sourceRectCG: CGRect(x: 80, y: 40, width: 1000, height: 600),
        displayBoundsCG: CGRect(x: 0, y: 0, width: 1440, height: 900),
        scaleFactor: 2.0
    )
    writer.appendCursorSample(hostTime: 504.50, mappedPoint: .init(x: 99, y: 99, insideFrame: true))

    let initialGeom = RecordingEventLog.SourceGeometrySnapshot(
        t: 0,
        sourceRect: RecordingEventLog.EventRect(x: 0, y: 0, width: 1000, height: 600),
        displayBounds: RecordingEventLog.EventRect(x: 0, y: 0, width: 1440, height: 900),
        scaleFactor: 2.0
    )
    let log = writer.buildLog(
        createdAt: .now,
        videoFileName: "test.mp4",
        source: .init(mode: .window, displayID: 1, windowID: 10, windowTitle: "App", applicationName: "App", initialGeometry: initialGeom),
        videoWidth: 2000,
        videoHeight: 1200,
        targetFrameRate: 60,
        scaleFactor: 2.0,
        audio: .init(systemAudioCaptured: true, microphoneRequested: false, microphoneCaptured: false),
        keyTimingEnabled: true,
        encodedDuration: 4.0,
        stopHostTime: 504.2
    )

    check(log.cursorSamples.count == 2, "Expected 2 aligned cursor samples, got \(log.cursorSamples.count)")
    checkApprox(log.cursorSamples[0].t, 0.0, "Near-start sample clamped to 0.0")
    checkApprox(log.cursorSamples[1].t, 4.0, "Post-end sample clamped to duration 4.0")
    check(log.events.count == 3, "Expected 3 events, got \(log.events.count)")
    checkApprox(log.events[0].timestamp, 1.5, "Mouse down aligned to 1.5s")
    checkApprox(log.events[2].timestamp, 2.0, "Key down aligned to 2.0s")
    check(log.geometryUpdates.count == 2, "Duplicate geometry deduplicated, distinct move kept (got \(log.geometryUpdates.count))")
    checkApprox(log.geometryUpdates[1].t, 2.4, "Moved geometry timestamp aligned to 2.4s")
}

private func testFileNaming() {
    print("Running testFileNaming...")

    var components = DateComponents()
    components.year = 2026
    components.month = 12
    components.day = 6
    components.hour = 1
    components.minute = 20
    components.second = 5
    components.timeZone = .current
    guard let date = Calendar(identifier: .gregorian).date(from: components) else {
        check(false, "Could not construct test date")
        return
    }

    let name = RecordingFileNaming.fileName(for: date)
    check(name == "MacSnap Recording 2026-12-06 at 01.20.05.mp4", "Unexpected file name: \(name)")
    check(RecordingFileNaming.isAutoGeneratedStem("MacSnap Recording 2026-12-06 at 01.20.05"), "Auto stem should match")
    check(RecordingFileNaming.isAutoGeneratedStem("MacSnap Recording 2026-12-06 at 01.20.05 2"), "Auto stem with suffix should match")
    check(!RecordingFileNaming.isAutoGeneratedStem("Product Demo"), "Custom stem should not match auto pattern")

    let folder = URL(filePath: "/tmp/example", directoryHint: .isDirectory)
    let existing: Set<String> = [
        folder.appending(path: "MacSnap Recording 2026-12-06 at 01.20.05.mp4").path(percentEncoded: false),
        folder.appending(path: "MacSnap Recording 2026-12-06 at 01.20.05 2.events.json").path(percentEncoded: false),
    ]
    let unique = RecordingFileNaming.uniqueVideoURL(in: folder, for: date) { url in
        existing.contains(url.path(percentEncoded: false))
    }
    check(unique.lastPathComponent == "MacSnap Recording 2026-12-06 at 01.20.05 3.mp4", "Expected collision suffix 3, got \(unique.lastPathComponent)")

    let sidecar = RecordingFileNaming.eventsSidecarURL(for: unique)
    check(sidecar.lastPathComponent == "MacSnap Recording 2026-12-06 at 01.20.05 3.events.json", "Unexpected sidecar name: \(sidecar.lastPathComponent)")
    check(RecordingFileNaming.isRecordingFile(URL(filePath: "/tmp/a.mp4")), ".mp4 recognized")
    check(RecordingFileNaming.isRecordingFile(URL(filePath: "/tmp/a.MOV")), ".MOV recognized")
    check(!RecordingFileNaming.isRecordingFile(URL(filePath: "/tmp/a.png")), ".png rejected")
}

private func testSyntheticVideoAndLibraryIntegration() async throws {
    print("Running testSyntheticVideoAndLibraryIntegration...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-f8a-test-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let videoURL = RecordingFileNaming.uniqueVideoURL(in: tempDir, for: .now)
    try await generateSyntheticMP4(at: videoURL, width: 640, height: 360, fps: 30, frameCount: 30)
    check(fm.fileExists(atPath: videoURL.path(percentEncoded: false)), "Synthetic MP4 should exist")

    let initialGeom = RecordingEventLog.SourceGeometrySnapshot(
        t: 0,
        sourceRect: .init(x: 0, y: 0, width: 320, height: 180),
        displayBounds: .init(x: 0, y: 0, width: 1440, height: 900),
        scaleFactor: 2.0
    )
    let log = RecordingEventLog(
        createdAt: .now,
        videoFileName: videoURL.lastPathComponent,
        source: .init(mode: .area, displayID: 1, windowID: nil, windowTitle: nil, applicationName: nil, initialGeometry: initialGeom),
        video: .init(width: 640, height: 360, targetFrameRate: 30, duration: 1.0, scaleFactor: 2.0, showsSystemCursor: false),
        audio: .init(systemAudioCaptured: true, microphoneRequested: false, microphoneCaptured: false),
        keyTimingEnabled: false,
        cursorSamples: [.init(t: 0.5, x: 320, y: 180, inside: true)],
        events: [.mouseDown(t: 0.5, x: 320, y: 180, button: .left, clickCount: 1, inside: true)],
        geometryUpdates: [initialGeom]
    )
    let sidecarURL = RecordingFileNaming.eventsSidecarURL(for: videoURL)
    try RecordingEventLogWriter.write(log, to: sidecarURL)
    check(fm.fileExists(atPath: sidecarURL.path(percentEncoded: false)), "Sidecar events.json should exist")

    let pngURL = tempDir.appending(path: "MacSnap 2026-12-06 at 01.00.00.png")
    try writeTinyPNG(at: pngURL)

    // Verify LibraryScanner excludes an in-progress recording URL until finished
    let activeRecordingURL = tempDir.appending(path: "MacSnap Recording 2026-12-06 at 01.30.00.mp4")
    try Data("in-progress".utf8).write(to: activeRecordingURL)
    let scannedWithExclusion = await LibraryScanner.scan(folder: tempDir, excluding: [activeRecordingURL])
    check(scannedWithExclusion.count == 2, "LibraryScanner must skip excluded active recording URL (got \(scannedWithExclusion.count))")
    check(!scannedWithExclusion.contains(where: { $0.url.lastPathComponent == activeRecordingURL.lastPathComponent }), "Excluded active recording must not appear in Library scan")
    try fm.removeItem(at: activeRecordingURL)

    let scanned = await LibraryScanner.scan(folder: tempDir)
    check(scanned.count == 2, "Expected 2 scanned items (1 MP4 + 1 PNG), got \(scanned.count)")

    guard let recordingItem = scanned.first(where: { $0.isVideo }),
          let imageItem = scanned.first(where: { !$0.isVideo }) else {
        check(false, "Expected both a recording item and an image item")
        return
    }

    check(recordingItem.kind == .recording, "Expected recordingItem.kind == .recording")
    check(recordingItem.pixelWidth == 640 && recordingItem.pixelHeight == 360, "Expected 640x360 video dimensions")
    check(recordingItem.hasEventLog, "Expected hasEventLog == true")
    checkApprox(recordingItem.duration ?? -1, 1.0, tolerance: 0.15, "Expected ~1.0s video duration")
    check(imageItem.kind == .image, "Expected imageItem.kind == .image")

    check(LibraryFilter.recordings.matches(recordingItem, pinnedURLs: []), "Recordings filter must match MP4")
    check(!LibraryFilter.recordings.matches(imageItem, pinnedURLs: []), "Recordings filter must not match PNG")
    check(LibraryFilter.all.matches(recordingItem, pinnedURLs: []), "All filter must match MP4")

    let thumbCache = ThumbnailCache()
    let libThumb = await thumbCache.image(for: recordingItem)
    check(libThumb != nil, "ThumbnailCache should generate a CGImage for MP4")
    if let libThumb {
        check(libThumb.width > 0 && libThumb.height > 0, "Library video thumbnail has positive dimensions")
    }
    let menuThumb = await MenuThumbnailRenderer.render(
        url: recordingItem.url,
        borderColor: CGColor(gray: 0.5, alpha: 0.5),
        increaseContrast: false
    )
    check(menuThumb != nil, "MenuThumbnailRenderer should generate a CGImage for MP4")

    let renamed = try await LibraryFileOperations.rename(recordingItem, to: "Walkthrough Demo")
    check(renamed.fileName == "Walkthrough Demo.mp4", "Renamed recording should preserve .mp4, got \(renamed.fileName)")
    check(renamed.displayTitle == "Walkthrough Demo", "Custom display title should be 'Walkthrough Demo'")
    let renamedSidecar = RecordingFileNaming.eventsSidecarURL(for: renamed.url)
    check(fm.fileExists(atPath: renamed.url.path(percentEncoded: false)), "Renamed MP4 exists")
    check(fm.fileExists(atPath: renamedSidecar.path(percentEncoded: false)), "Renamed events.json sidecar exists")
    check(!fm.fileExists(atPath: sidecarURL.path(percentEncoded: false)), "Old events.json sidecar removed after rename")

    let (trashed, trashErrors) = await LibraryFileOperations.trash([renamed])
    check(trashErrors.isEmpty && trashed.count == 1, "Trash recording should succeed cleanly")
    check(!fm.fileExists(atPath: renamed.url.path(percentEncoded: false)), "MP4 moved to Trash")
    check(!fm.fileExists(atPath: renamedSidecar.path(percentEncoded: false)), "events.json sidecar moved to Trash")

    let (restored, restoreErrors) = await LibraryFileOperations.restore(trashed)
    check(restoreErrors.isEmpty && restored.count == 1, "Restore recording should succeed cleanly")
    check(fm.fileExists(atPath: renamed.url.path(percentEncoded: false)), "Restored MP4 exists")
    check(fm.fileExists(atPath: renamedSidecar.path(percentEncoded: false)), "Restored events.json sidecar exists")
}

@main
struct RecordingCoreTestRunner {
    static func main() async {
        do {
            try testEventLogSchemaAndPrivacy()
            try testEventLogSchemaVersionValidation()
            testCoordinateMapping()
            testTimestampAlignmentAndWriter()
            testFileNaming()
            await testSessionBridgeA3AndA4()
            try await testCoordinatorA1A2A4StateMachine()
            try await testSyntheticVideoAndLibraryIntegration()
        } catch {
            failedCount += 1
            print("UNCAUGHT ERROR: \(error)")
        }

        print("Results: \(passedCount) passed, \(failedCount) failed")
        if failedCount > 0 {
            exit(1)
        }
    }
}
