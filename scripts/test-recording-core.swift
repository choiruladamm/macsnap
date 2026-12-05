import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ScreenCaptureKit
import Synchronization

// Standalone verification harness for F8a recording core, F8b auto-zoom planner/camera/cursor/export,
// and Library video integration.
//
// Run unit + offline E2E export tests:
//   ./scripts/run-recording-core-tests.sh
//
// Also run 60s 1080p60 memory/cancel benchmark and/or export PR screenshot frames:
//   ./scripts/run-recording-core-tests.sh --benchmark --save-screenshots docs/screenshots/recording-f8b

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

private nonisolated func currentPhysicalFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
    let result = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
        }
    }
    guard result == KERN_SUCCESS else { return 0.0 }
    return Double(info.phys_footprint) / (1024.0 * 1024.0)
}

// MARK: - Synthetic MP4 Generator (AVAssetWriter with Video + Optional Tone Audio)

private func generateSyntheticMP4(
    at url: URL,
    width: Int,
    height: Int,
    fps: Int,
    frameCount: Int,
    includeAudioTone: Bool = false,
    renderWorkspacePattern: Bool = false
) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let videoSettings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: max(2_000_000, width * height * 3),
            AVVideoMaxKeyFrameIntervalKey: fps,
        ],
    ]
    let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
    videoInput.expectsMediaDataInRealTime = false

    let sourceAttributes: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
    ]
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: videoInput,
        sourcePixelBufferAttributes: sourceAttributes
    )

    guard writer.canAdd(videoInput) else {
        throw NSError(domain: "SyntheticVideo", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot add video input"])
    }
    writer.add(videoInput)

    var audioInput: AVAssetWriterInput?
    if includeAudioTone {
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else {
            throw NSError(domain: "SyntheticVideo", code: 10, userInfo: [NSLocalizedDescriptionKey: "Cannot add audio input"])
        }
        writer.add(input)
        audioInput = input
    }

    guard writer.startWriting() else {
        throw writer.error ?? NSError(domain: "SyntheticVideo", code: 2)
    }
    writer.startSession(atSourceTime: .zero)

    guard let pool = adaptor.pixelBufferPool else {
        throw NSError(domain: "SyntheticVideo", code: 3, userInfo: [NSLocalizedDescriptionKey: "No pixel buffer pool"])
    }

    // Pre-build a static base frame for fast 60s 1080p60 generation, then stamp a moving progress bar per frame.
    let bytesPerPixel = 4
    let baseBytesPerRow = width * bytesPerPixel
    var baseImageBytes = [UInt8](repeating: 0, count: baseBytesPerRow * height)
    if renderWorkspacePattern {
        renderMockWorkspaceBackground(into: &baseImageBytes, width: width, height: height, bytesPerRow: baseBytesPerRow)
    }

    // Prepare audio format description if tone requested.
    let sampleRate = 48_000
    let audioSamplesPerChunk = 1024
    let totalAudioSamples = Int((Double(frameCount) / Double(fps)) * Double(sampleRate))
    var audioFormatDesc: CMAudioFormatDescription?
    if includeAudioTone {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &audioFormatDesc
        )
    }

    var nextVideoFrame = 0
    var nextAudioSample = 0

    // Interleave video and audio appends so AVAssetWriter never stalls waiting on one track.
    while nextVideoFrame < frameCount || (audioInput != nil && nextAudioSample < totalAudioSamples) {
        var didWork = false

        if nextVideoFrame < frameCount && videoInput.isReadyForMoreMediaData {
            autoreleasepool {
                var pixelBufferOut: CVPixelBuffer?
                let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOut)
                if status == kCVReturnSuccess, let pixelBuffer = pixelBufferOut {
                    CVPixelBufferLockBaseAddress(pixelBuffer, [])
                    if let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) {
                        let dstBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
                        let dst = baseAddress.assumingMemoryBound(to: UInt8.self)
                        if renderWorkspacePattern {
                            baseImageBytes.withUnsafeBytes { srcRaw in
                                guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                                for y in 0..<height {
                                    memcpy(dst.advanced(by: y * dstBytesPerRow), src.advanced(by: y * baseBytesPerRow), baseBytesPerRow)
                                }
                            }
                            // Draw a crisp animated progress indicator bar along the bottom edge.
                            let barHeight = max(6, height / 60)
                            let barYStart = height - barHeight - max(8, height / 45)
                            let progressW = Int(Double(width - 80) * (Double(nextVideoFrame) / Double(max(1, frameCount - 1))))
                            for y in barYStart..<(barYStart + barHeight) {
                                let row = y * dstBytesPerRow
                                for x in 40..<(40 + progressW) {
                                    let off = row + x * 4
                                    dst[off + 0] = 245 // B
                                    dst[off + 1] = 175 // G
                                    dst[off + 2] = 65  // R
                                    dst[off + 3] = 255 // A
                                }
                            }
                        } else {
                            let shade = UInt8((nextVideoFrame * 7) % 255)
                            for y in 0..<height {
                                let rowStart = y * dstBytesPerRow
                                for x in 0..<width {
                                    let offset = rowStart + x * 4
                                    dst[offset + 0] = shade
                                    dst[offset + 1] = 120
                                    dst[offset + 2] = 200
                                    dst[offset + 3] = 255
                                }
                            }
                        }
                    }
                    CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
                    let pts = CMTime(value: CMTimeValue(nextVideoFrame), timescale: CMTimeScale(fps))
                    _ = adaptor.append(pixelBuffer, withPresentationTime: pts)
                }
            }
            nextVideoFrame += 1
            didWork = true
        }

        if let audioInput,
           let formatDesc = audioFormatDesc,
           nextAudioSample < totalAudioSamples,
           audioInput.isReadyForMoreMediaData {
            let chunkCount = min(audioSamplesPerChunk, totalAudioSamples - nextAudioSample)
            if let sampleBuffer = makeToneSampleBuffer(
                startSample: nextAudioSample,
                sampleCount: chunkCount,
                sampleRate: sampleRate,
                frequencyHz: 440.0,
                formatDescription: formatDesc
            ) {
                _ = audioInput.append(sampleBuffer)
            }
            nextAudioSample += chunkCount
            didWork = true
        }

        if !didWork {
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    videoInput.markAsFinished()
    audioInput?.markAsFinished()
    let endTime = CMTime(value: CMTimeValue(frameCount), timescale: CMTimeScale(fps))
    writer.endSession(atSourceTime: endTime)
    await writer.finishWriting()
    if writer.status != .completed {
        throw writer.error ?? NSError(domain: "SyntheticVideo", code: 6)
    }
}

/// Draws a clean macOS-style synthetic workspace canvas with 4 distinctly colored quadrant cards
/// so both human visual inspection and automated pixel-coverage assertions are unmistakable.
private func renderMockWorkspaceBackground(into bytes: inout [UInt8], width: Int, height: Int, bytesPerRow: Int) {
    // Base neutral dark slate canvas + subtle 64px grid lines.
    for y in 0..<height {
        let row = y * bytesPerRow
        let isGridY = (y % 64 == 0)
        for x in 0..<width {
            let off = row + x * 4
            let isGrid = isGridY || (x % 64 == 0)
            bytes[off + 0] = isGrid ? 48 : 34 // B
            bytes[off + 1] = isGrid ? 42 : 30 // G
            bytes[off + 2] = isGrid ? 38 : 28 // R
            bytes[off + 3] = 255
        }
    }

    func fillRect(normX: Double, normY: Double, normW: Double, normH: Double, r: UInt8, g: UInt8, b: UInt8) {
        let x0 = max(0, Int((normX * Double(width)).rounded()))
        let y0 = max(0, Int((normY * Double(height)).rounded()))
        let x1 = min(width, Int(((normX + normW) * Double(width)).rounded()))
        let y1 = min(height, Int(((normY + normH) * Double(height)).rounded()))
        for y in y0..<y1 {
            let row = y * bytesPerRow
            for x in x0..<x1 {
                let off = row + x * 4
                let isBorder = x < x0 + 3 || x >= x1 - 3 || y < y0 + 3 || y >= y1 - 3
                bytes[off + 0] = isBorder ? 255 : b
                bytes[off + 1] = isBorder ? 255 : g
                bytes[off + 2] = isBorder ? 255 : r
                bytes[off + 3] = 255
            }
        }
    }

    // Top-left: vibrant crimson target card (clicked in E2E test!)
    fillRect(normX: 0.08, normY: 0.10, normW: 0.22, normH: 0.22, r: 225, g: 45, b: 58)
    // Top-right: emerald target card
    fillRect(normX: 0.70, normY: 0.10, normW: 0.22, normH: 0.22, r: 32, g: 185, b: 105)
    // Bottom-left: amber target card
    fillRect(normX: 0.08, normY: 0.64, normW: 0.22, normH: 0.22, r: 235, g: 165, b: 30)
    // Bottom-right: indigo target card (clicked second in E2E test!)
    fillRect(normX: 0.70, normY: 0.64, normW: 0.22, normH: 0.22, r: 80, g: 95, b: 235)
    // Center: light gray reference toolbar
    fillRect(normX: 0.38, normY: 0.44, normW: 0.24, normH: 0.12, r: 195, g: 200, b: 210)
}

private func makeToneSampleBuffer(
    startSample: Int,
    sampleCount: Int,
    sampleRate: Int,
    frequencyHz: Double,
    formatDescription: CMAudioFormatDescription
) -> CMSampleBuffer? {
    let byteCount = sampleCount * 4 // 2 channels * Int16
    var blockBuffer: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault,
        memoryBlock: nil,
        blockLength: byteCount,
        blockAllocator: kCFAllocatorDefault,
        customBlockSource: nil,
        offsetToData: 0,
        dataLength: byteCount,
        flags: 0,
        blockBufferOut: &blockBuffer
    ) == kCMBlockBufferNoErr, let blockBuffer else {
        return nil
    }

    var pcm = [Int16](repeating: 0, count: sampleCount * 2)
    let twoPiFreq = 2.0 * Double.pi * frequencyHz / Double(sampleRate)
    for i in 0..<sampleCount {
        let sample = Int16(sin(Double(startSample + i) * twoPiFreq) * 8_000.0)
        pcm[i * 2] = sample
        pcm[i * 2 + 1] = sample
    }
    pcm.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        _ = CMBlockBufferReplaceDataBytes(
            with: base,
            blockBuffer: blockBuffer,
            offsetIntoDestination: 0,
            dataLength: byteCount
        )
    }

    var timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
        presentationTimeStamp: CMTime(value: CMTimeValue(startSample), timescale: CMTimeScale(sampleRate)),
        decodeTimeStamp: .invalid
    )
    var sampleBuffer: CMSampleBuffer?
    let status = CMSampleBufferCreate(
        allocator: kCFAllocatorDefault,
        dataBuffer: blockBuffer,
        dataReady: true,
        makeDataReadyCallback: nil,
        refcon: nil,
        formatDescription: formatDescription,
        sampleCount: sampleCount,
        sampleTimingEntryCount: 1,
        sampleTimingArray: &timing,
        sampleSizeEntryCount: 0,
        sampleSizeArray: nil,
        sampleBufferOut: &sampleBuffer
    )
    return status == noErr ? sampleBuffer : nil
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

private func writePNG(_ image: CGImage, to url: URL, maxWidth: Int = 960) throws {
    let scale = min(1.0, Double(maxWidth) / Double(max(1, image.width)))
    let outW = max(2, Int((Double(image.width) * scale).rounded()))
    let outH = max(2, Int((Double(image.height) * scale).rounded()))
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: outW,
        height: outH,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "WritePNG", code: 1)
    }
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: outW, height: outH))
    guard let scaled = ctx.makeImage() else {
        throw NSError(domain: "WritePNG", code: 2)
    }
    let rep = NSBitmapImageRep(cgImage: scaled)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "WritePNG", code: 3)
    }
    try data.write(to: url)
}

/// Computes the fraction of pixels in `image` that strongly match crimson (R > 160, G < 90, B < 100).
private func crimsonPixelFraction(in image: CGImage) -> Double {
    let w = image.width
    let h = image.height
    guard w > 0, h > 0 else { return 0.0 }
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: &pixels,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return 0.0
    }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    var matches = 0
    let total = w * h
    for i in 0..<total {
        let r = pixels[i * 4 + 0]
        let g = pixels[i * 4 + 1]
        let b = pixels[i * 4 + 2]
        if r > 160 && g < 95 && b < 105 {
            matches += 1
        }
    }
    return Double(matches) / Double(total)
}

/// Computes the fraction of pixels in `image` with a strong cool/blue ripple tint (B > 155 and B > R + 20, or high B > 140 on red).
private func blueRipplePixelFraction(in image: CGImage) -> Double {
    let w = image.width
    let h = image.height
    guard w > 0, h > 0 else { return 0.0 }
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: &pixels,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return 0.0
    }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    var matches = 0
    // Restrict check to the top-left quadrant where click #1 happens (avoids the bottom-right indigo card).
    let maxX = w / 2
    let maxY = h / 2
    for y in 0..<maxY {
        let row = y * w
        for x in 0..<maxX {
            let idx = (row + x) * 4
            let r = Int(pixels[idx + 0])
            let g = Int(pixels[idx + 1])
            let b = Int(pixels[idx + 2])
            if b > 145 && g > 105 && b > r + 15 {
                matches += 1
            }
        }
    }
    return Double(matches) / Double(max(1, maxX * maxY))
}

private func makeTestLog(
    width: Int = 1920,
    height: Int = 1080,
    duration: Double = 10.0,
    fps: Int = 60,
    cursorSamples: [RecordingEventLog.CursorSample] = [],
    events: [RecordingEventLog.InputEvent] = []
) -> RecordingEventLog {
    let geom = RecordingEventLog.SourceGeometrySnapshot(
        t: 0,
        sourceRect: .init(x: 0, y: 0, width: Double(width) / 2.0, height: Double(height) / 2.0),
        displayBounds: .init(x: 0, y: 0, width: Double(width) / 2.0, height: Double(height) / 2.0),
        scaleFactor: 2.0
    )
    return RecordingEventLog(
        createdAt: Date(timeIntervalSince1970: 1_796_500_000),
        videoFileName: "synthetic.mp4",
        source: .init(mode: .screen, displayID: 1, windowID: nil, windowTitle: nil, applicationName: nil, initialGeometry: geom),
        video: .init(width: width, height: height, targetFrameRate: fps, duration: duration, scaleFactor: 2.0, showsSystemCursor: false),
        audio: .init(systemAudioCaptured: true, microphoneRequested: false, microphoneCaptured: false),
        keyTimingEnabled: true,
        cursorSamples: cursorSamples,
        events: events,
        geometryUpdates: [geom]
    )
}

// MARK: - F8a Test Suites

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

    // F8b zoomed export naming + collision avoidance
    let master = folder.appending(path: "MacSnap Recording 2026-12-06 at 01.20.05.mp4")
    let zoomed1 = RecordingFileNaming.zoomedExportURL(for: master) { _ in false }
    check(zoomed1.lastPathComponent == "MacSnap Recording 2026-12-06 at 01.20.05 (zoomed).mp4", "Expected (zoomed).mp4, got \(zoomed1.lastPathComponent)")
    check(zoomed1 != master, "Zoomed URL must never equal master URL")

    let zoomedExisting: Set<String> = [zoomed1.path(percentEncoded: false)]
    let zoomed2 = RecordingFileNaming.zoomedExportURL(for: master) { zoomedExisting.contains($0.path(percentEncoded: false)) }
    check(zoomed2.lastPathComponent == "MacSnap Recording 2026-12-06 at 01.20.05 (zoomed) 2.mp4", "Expected (zoomed) 2.mp4, got \(zoomed2.lastPathComponent)")
}

// MARK: - F8b Planner, Camera, and Cursor Unit Tests

private func testZoomPlanner() throws {
    print("Running testZoomPlanner...")
    let config = ZoomPlannerConfig.default // 1.8x, medium, idle=1.5s, mergeWindow=2.0s, leadIn=0.12s

    // 1. Single click -> 1 segment at 1.8x centered on click, ends after ~1.5s idle
    let singleClickLog = makeTestLog(
        duration: 8.0,
        events: [.mouseDown(t: 2.0, x: 960, y: 540, button: .left, clickCount: 1, inside: true)]
    )
    let singleSegments = ZoomPlanner.plan(log: singleClickLog, config: config)
    check(singleSegments.count == 1, "Single click should produce 1 segment, got \(singleSegments.count)")
    if let seg = singleSegments.first {
        checkApprox(seg.startTime, 2.0 - config.leadInSeconds, tolerance: 1e-4, "Single click startTime")
        checkApprox(seg.endTime, 2.0 + config.idleZoomOutSeconds, tolerance: 1e-4, "Single click idle zoom-out endTime")
        checkApprox(seg.zoomLevel, 1.8, tolerance: 1e-4, "Default zoom level 1.8x")
        checkApprox(seg.focus.x, 0.5, tolerance: 1e-4, "Single click center X")
        checkApprox(seg.focus.y, 0.5, tolerance: 1e-4, "Single click center Y")
        check(seg.source == .click, "Single click source should be .click")
    }

    // Determinism + Codable round-trip (F8c contract)
    let singleSegmentsAgain = ZoomPlanner.plan(log: singleClickLog, config: config)
    check(singleSegments == singleSegmentsAgain, "ZoomPlanner must be 100% deterministic including stable UUIDs")
    let encodedSegs = try JSONEncoder().encode(singleSegments)
    let decodedSegs = try JSONDecoder().decode([ZoomSegment].self, from: encodedSegs)
    check(decodedSegs == singleSegments, "ZoomSegment Codable round-trip must preserve IDs and fields")

    // 2. Click cluster merge: two nearby clicks within 2s merge into ONE segment
    let clusterLog = makeTestLog(
        duration: 10.0,
        events: [
            .mouseDown(t: 1.5, x: 800, y: 500, button: .left, clickCount: 1, inside: true),
            .mouseDown(t: 2.8, x: 900, y: 540, button: .left, clickCount: 1, inside: true),
        ]
    )
    let clusterSegments = ZoomPlanner.plan(log: clusterLog, config: config)
    check(clusterSegments.count == 1, "Nearby clicks within 2s should merge into 1 segment, got \(clusterSegments.count)")
    if let seg = clusterSegments.first {
        checkApprox(seg.startTime, 1.5 - config.leadInSeconds, tolerance: 1e-4, "Cluster startTime anchored to first click")
        checkApprox(seg.endTime, 2.8 + config.idleZoomOutSeconds, tolerance: 1e-4, "Cluster endTime extends to second click + idle")
    }

    // 3. Distant clicks stay separate and non-overlapping
    let distantLog = makeTestLog(
        duration: 10.0,
        events: [
            .mouseDown(t: 1.0, x: 150, y: 150, button: .left, clickCount: 1, inside: true),
            .mouseDown(t: 2.6, x: 1750, y: 950, button: .left, clickCount: 1, inside: true),
        ]
    )
    let distantSegments = ZoomPlanner.plan(log: distantLog, config: config)
    check(distantSegments.count == 2, "Distant clicks should produce 2 segments, got \(distantSegments.count)")
    if distantSegments.count == 2 {
        check(distantSegments[0].endTime <= distantSegments[1].startTime + 1e-9, "Segments must be non-overlapping")
    }

    // 4. Edge clamping: top-left & bottom-right corner clicks stay strictly clamped to valid viewport centers
    let cornerLog = makeTestLog(
        duration: 12.0,
        events: [
            .mouseDown(t: 1.0, x: 8, y: 10, button: .left, clickCount: 1, inside: true),
            .mouseDown(t: 6.0, x: 1912, y: 1072, button: .left, clickCount: 1, inside: true),
        ]
    )
    let cornerSegments = ZoomPlanner.plan(log: cornerLog, config: config)
    check(cornerSegments.count == 2, "Expected 2 corner segments, got \(cornerSegments.count)")
    let minCenter = 0.5 / config.zoomLevel
    let maxCenter = 1.0 - minCenter
    if cornerSegments.count == 2 {
        checkApprox(cornerSegments[0].focus.x, minCenter, tolerance: 1e-4, "Top-left X clamped to half-viewport")
        checkApprox(cornerSegments[0].focus.y, minCenter, tolerance: 1e-4, "Top-left Y clamped to half-viewport")
        checkApprox(cornerSegments[1].focus.x, maxCenter, tolerance: 1e-4, "Bottom-right X clamped to 1 - half-viewport")
        checkApprox(cornerSegments[1].focus.y, maxCenter, tolerance: 1e-4, "Bottom-right Y clamped to 1 - half-viewport")
    }

    // 5. Minimum segment duration: click right before end of video is discarded (no flicker)
    let tailClickLog = makeTestLog(
        duration: 5.0,
        events: [.mouseDown(t: 4.85, x: 960, y: 540, button: .left, clickCount: 1, inside: true)]
    )
    check(ZoomPlanner.plan(log: tailClickLog, config: config).isEmpty, "Micro-segment at end of video should be dropped")

    // 6. Outside-frame clicks are ignored
    let outsideLog = makeTestLog(
        duration: 5.0,
        events: [.mouseDown(t: 1.5, x: -40, y: 200, button: .left, clickCount: 1, inside: false)]
    )
    check(ZoomPlanner.plan(log: outsideLog, config: config).isEmpty, "Outside-frame clicks must be ignored")

    // 7. Typing bursts: extend click segment AND create standalone typing segment near last click/cursor
    let typingExtendLog = makeTestLog(
        duration: 12.0,
        events: [
            .mouseDown(t: 1.0, x: 600, y: 400, button: .left, clickCount: 1, inside: true),
            .keyDown(t: 1.5),
            .keyDown(t: 1.8),
            .keyDown(t: 2.2),
            .keyDown(t: 2.6),
            .keyDown(t: 3.1),
        ]
    )
    let typingExtendSegs = ZoomPlanner.plan(log: typingExtendLog, config: config)
    check(typingExtendSegs.count == 1, "Typing burst after click should extend into 1 segment")
    if let seg = typingExtendSegs.first {
        checkApprox(seg.endTime, 3.1 + config.idleZoomOutSeconds, tolerance: 1e-4, "Typing burst extends zoom until last key + idle")
    }

    let standaloneTypingLog = makeTestLog(
        duration: 10.0,
        cursorSamples: [.init(t: 1.0, x: 1400, y: 700, inside: true)],
        events: [.keyDown(t: 2.0), .keyDown(t: 2.2), .keyDown(t: 2.4), .keyDown(t: 2.6)]
    )
    let standaloneTypingSegs = ZoomPlanner.plan(log: standaloneTypingLog, config: config)
    check(standaloneTypingSegs.count == 1, "Standalone typing burst (>= 3 keys) should create a typing segment")
    if let seg = standaloneTypingSegs.first {
        check(seg.source == .typing, "Standalone typing segment source should be .typing")
        checkApprox(seg.focus.x, min(1400.0 / 1920.0, maxCenter), tolerance: 0.01, "Typing focus uses cursor position")
    }
}

private func testCameraSpringAndDeadZone() {
    print("Running testCameraSpringAndDeadZone...")

    // 1. Critically damped spring: monotonic settle, strictly zero overshoot
    let zoomInSeg = ZoomSegment(
        startTime: 1.0,
        endTime: 3.0,
        zoomLevel: 1.8,
        focus: ZoomFocusPoint(x: 0.5, y: 0.5)
    )
    let camera = ZoomCameraTimeline(
        duration: 6.0,
        videoSize: CGSize(width: 1920, height: 1080),
        segments: [zoomInSeg],
        cursorSamples: []
    )

    // Before segment starts: stays at 1.0x full frame
    checkApprox(camera.cameraRect(at: 0.5).zoomLevel, 1.0, tolerance: 1e-5, "Before segment: full frame 1.0x")

    // Zoom-in phase [1.0, 3.0]: monotonically non-decreasing, NEVER overshoots 1.8x
    var prevZoom = 1.0
    var maxZoomSeen = 1.0
    for i in 0...120 {
        let t = 1.0 + Double(i) / 60.0
        let rect = camera.cameraRect(at: t)
        check(rect.zoomLevel >= prevZoom - 1e-5, "Zoom-in must be monotonic (t=\(t): \(rect.zoomLevel) < \(prevZoom))")
        check(rect.zoomLevel <= 1.8 + 1e-5, "Zoom-in must not overshoot 1.8x (t=\(t): \(rect.zoomLevel))")
        check(rect.x >= -1e-9 && rect.y >= -1e-9 && rect.x + rect.width <= 1.0 + 1e-9 && rect.y + rect.height <= 1.0 + 1e-9,
              "Camera rect must stay inside [0,1] bounds")
        prevZoom = rect.zoomLevel
        maxZoomSeen = max(maxZoomSeen, rect.zoomLevel)
    }
    check(maxZoomSeen > 1.75, "Camera should settle close to 1.8x inside segment (got \(maxZoomSeen))")

    // Zoom-out phase [3.05, 5.5]: monotonically non-increasing back to 1.0x, never < 1.0
    var prevOutZoom = camera.cameraRect(at: 3.05).zoomLevel
    for i in 1...140 {
        let t = 3.05 + Double(i) / 60.0
        let rect = camera.cameraRect(at: t)
        check(rect.zoomLevel <= prevOutZoom + 1e-5, "Zoom-out must be monotonic (t=\(t): \(rect.zoomLevel) > \(prevOutZoom))")
        check(rect.zoomLevel >= 1.0 - 1e-5, "Zoom-out must not undershoot 1.0x (t=\(t): \(rect.zoomLevel))")
        prevOutZoom = rect.zoomLevel
    }
    checkApprox(camera.cameraRect(at: 5.5).zoomLevel, 1.0, tolerance: 0.01, "Camera settles back to 1.0x after idle")

    // 2. Dead-zone follow: small cursor jitters inside segment produce ZERO pan; large move pans smoothly
    var jitterSamples: [RecordingEventLog.CursorSample] = []
    for i in 0...300 {
        let t = Double(i) / 60.0
        let x: Double
        let y: Double
        if t < 3.0 {
            // Small ±35px jitter around center (960, 540) — well inside 48% dead-zone of 1.8x viewport (~256px half-extent)
            x = 960.0 + sin(t * 17.0) * 35.0
            y = 540.0 + cos(t * 13.0) * 25.0
        } else {
            // Deliberate pan to far right (1700, 540) — exits dead-zone
            x = 1700.0
            y = 540.0
        }
        jitterSamples.append(.init(t: t, x: x, y: y, inside: true))
    }

    let longSegment = ZoomSegment(
        startTime: 0.2,
        endTime: 5.0,
        zoomLevel: 1.8,
        focus: ZoomFocusPoint(x: 0.5, y: 0.5)
    )
    let deadZoneCamera = ZoomCameraTimeline(
        duration: 5.5,
        videoSize: CGSize(width: 1920, height: 1080),
        segments: [longSegment],
        cursorSamples: jitterSamples
    )

    let settledCenterAt1_5 = deadZoneCamera.cameraRect(at: 1.5).center
    let settledCenterAt2_8 = deadZoneCamera.cameraRect(at: 2.8).center
    checkApprox(settledCenterAt1_5.x, 0.5, tolerance: 1e-4, "Dead-zone keeps X rock-steady during jitter (1.5s)")
    checkApprox(settledCenterAt2_8.x, 0.5, tolerance: 1e-4, "Dead-zone keeps X rock-steady during jitter (2.8s)")
    checkApprox(settledCenterAt2_8.y, 0.5, tolerance: 1e-4, "Dead-zone keeps Y rock-steady during jitter (2.8s)")

    let pannedCenterAt4_2 = deadZoneCamera.cameraRect(at: 4.2).center
    check(pannedCenterAt4_2.x > 0.65, "Large cursor move outside dead-zone should pan camera right (got \(pannedCenterAt4_2.x))")
    check(pannedCenterAt4_2.x <= 1.0 - (0.5 / 1.8) + 1e-4, "Panned camera must remain clamped to frame edge")

    // 3. Random-access determinism (F8c scrubbing)
    let rA = deadZoneCamera.cameraRect(at: 2.345)
    _ = deadZoneCamera.cameraRect(at: 4.9)
    _ = deadZoneCamera.cameraRect(at: 0.1)
    let rB = deadZoneCamera.cameraRect(at: 2.345)
    check(rA == rB, "Random-access camera evaluation must be order-independent")
}

private func testCursorTimeline() {
    print("Running testCursorTimeline...")

    let samples: [RecordingEventLog.CursorSample] = [
        .init(t: 0.0, x: 200, y: 200, inside: true),
        .init(t: 0.5, x: 600, y: 400, inside: true),
        .init(t: 1.0, x: 600, y: 400, inside: true),
        .init(t: 4.5, x: 600, y: 400, inside: true),
        .init(t: 4.7, x: 900, y: 500, inside: true),
    ]
    let events: [RecordingEventLog.InputEvent] = [
        .mouseDown(t: 0.6, x: 600, y: 400, button: .left, clickCount: 1, inside: true),
        .mouseUp(t: 0.72, x: 600, y: 400, button: .left, inside: true),
    ]

    let timeline = CursorTimeline(
        duration: 5.5,
        videoSize: CGSize(width: 1000, height: 1000),
        cursorSamples: samples,
        events: events,
        style: RecordingCursorStyle(
            size: .large,
            showClickHighlight: true,
            hideWhenIdle: true,
            idleHideDelaySeconds: 2.0,
            smoothingEnabled: true
        )
    )

    // Mid-ripple right after click
    let clickState = timeline.state(at: 0.75)
    check(clickState.opacity > 0.95, "Cursor visible during click")
    check(clickState.ripples.count == 1, "Click ripple active 0.15s after mouseDown")
    if let ripple = clickState.ripples.first {
        check(ripple.progress > 0.25 && ripple.progress < 0.45, "Ripple progress mid-animation (got \(ripple.progress))")
    }

    // Ripple finished after 0.42s
    let postRipple = timeline.state(at: 1.2)
    check(postRipple.ripples.isEmpty, "Click ripple clears after animation duration")

    // Idle hide after 2.0s + 0.25s fade
    let idleState = timeline.state(at: 3.6)
    checkApprox(idleState.opacity, 0.0, tolerance: 0.01, "Cursor hides after idle delay")

    // Reappears when cursor moves at t = 4.7
    let wakeState = timeline.state(at: 4.95)
    check(wakeState.opacity > 0.9, "Cursor fades back in on movement (got \(wakeState.opacity))")
    check(wakeState.position.x > 0.75, "Cursor smoothly follows movement to new position (got \(wakeState.position.x))")

    // With hideWhenIdle == false, cursor stays visible
    let alwaysVisible = CursorTimeline(
        duration: 5.5,
        videoSize: CGSize(width: 1000, height: 1000),
        cursorSamples: samples,
        events: events,
        style: RecordingCursorStyle(
            size: .normal,
            showClickHighlight: false,
            hideWhenIdle: false,
            idleHideDelaySeconds: 2.0,
            smoothingEnabled: true
        )
    )
    checkApprox(alwaysVisible.state(at: 3.6).opacity, 1.0, tolerance: 0.01, "Cursor stays visible when hideWhenIdle is false")
    check(alwaysVisible.state(at: 0.75).ripples.isEmpty, "Ripples disabled when showClickHighlight is false")

    // Vector glyph renders cleanly
    let glyph = CursorVectorRenderer.renderPointerGlyph(pixelHeight: 44)
    check(glyph != nil, "CursorVectorRenderer should synthesize original vector cursor glyph")
}

// MARK: - F8b End-to-End Offline Export Test (Synthetic Master + Audio + Events -> Export -> Frame Verify)

private func testEndToEndAutoZoomExport(screenshotDir: URL?) async throws {
    print("Running testEndToEndAutoZoomExport...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-f8b-e2e-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let width = 1280
    let height = 720
    let fps = 30
    let duration = 6.0
    let frameCount = Int(duration) * fps

    let masterURL = tempDir.appending(path: "MacSnap Recording 2026-12-06 at 01.30.00.mp4")
    try await generateSyntheticMP4(
        at: masterURL,
        width: width,
        height: height,
        fps: fps,
        frameCount: frameCount,
        includeAudioTone: true,
        renderWorkspacePattern: true
    )

    // Click #1 at t=1.2s right on the top-left crimson target card (center ~0.19, 0.21)
    let click1X = Double(width) * 0.19
    let click1Y = Double(height) * 0.21
    // Click #2 at t=4.6s right on the bottom-right indigo target card (center ~0.81, 0.75)
    let click2X = Double(width) * 0.81
    let click2Y = Double(height) * 0.75

    var cursorSamples: [RecordingEventLog.CursorSample] = []
    for i in 0...(Int(duration) * 60) {
        let t = Double(i) / 60.0
        let x: Double
        let y: Double
        if t < 0.6 {
            x = Double(width) * 0.5
            y = Double(height) * 0.5
        } else if t < 1.2 {
            let u = (t - 0.6) / 0.6
            x = Double(width) * 0.5 + (click1X - Double(width) * 0.5) * u
            y = Double(height) * 0.5 + (click1Y - Double(height) * 0.5) * u
        } else if t < 4.0 {
            x = click1X
            y = click1Y
        } else if t < 4.6 {
            let u = (t - 4.0) / 0.6
            x = click1X + (click2X - click1X) * u
            y = click1Y + (click2Y - click1Y) * u
        } else {
            x = click2X
            y = click2Y
        }
        cursorSamples.append(.init(t: t, x: x, y: y, inside: true))
    }

    let events: [RecordingEventLog.InputEvent] = [
        .mouseDown(t: 1.2, x: click1X, y: click1Y, button: .left, clickCount: 1, inside: true),
        .mouseUp(t: 1.32, x: click1X, y: click1Y, button: .left, inside: true),
        .mouseDown(t: 4.6, x: click2X, y: click2Y, button: .left, clickCount: 1, inside: true),
        .mouseUp(t: 4.72, x: click2X, y: click2Y, button: .left, inside: true),
    ]

    let log = makeTestLog(
        width: width,
        height: height,
        duration: duration,
        fps: fps,
        cursorSamples: cursorSamples,
        events: events
    )
    let sidecarURL = RecordingFileNaming.eventsSidecarURL(for: masterURL)
    try RecordingEventLogWriter.write(log, to: sidecarURL)

    // Snapshot master + sidecar bytes BEFORE export to verify non-destructive guarantee
    let masterBytesBefore = try Data(contentsOf: masterURL)
    let sidecarBytesBefore = try Data(contentsOf: sidecarURL)

    let progressTracker = Mutex<[Double]>([])
    let result = try await RecordingExporter.export(
        masterVideoURL: masterURL,
        config: .default
    ) { progress in
        progressTracker.withLock { $0.append(progress) }
    }

    check(fm.fileExists(atPath: result.outputURL.path(percentEncoded: false)), "Zoomed export MP4 must exist")
    check(result.outputURL.lastPathComponent == "MacSnap Recording 2026-12-06 at 01.30.00 (zoomed).mp4",
          "Export filename must be '<name> (zoomed).mp4', got \(result.outputURL.lastPathComponent)")
    check(result.segmentCount == 2, "Expected 2 planned zoom segments, got \(result.segmentCount)")
    let reportedProgress = progressTracker.withLock { $0 }
    check(reportedProgress.first == 0.0 && reportedProgress.last == 1.0, "Progress should start at 0 and finish at 1")

    // Verify master and sidecar are byte-for-byte untouched
    check(try Data(contentsOf: masterURL) == masterBytesBefore, "Master MP4 must remain untouched after export")
    check(try Data(contentsOf: sidecarURL) == sidecarBytesBefore, "Events sidecar must remain untouched after export")

    // Verify exported asset tracks and duration
    let exportedAsset = AVURLAsset(url: result.outputURL)
    let exportedDuration = try await exportedAsset.load(.duration).seconds
    checkApprox(exportedDuration, duration, tolerance: 0.15, "Exported video duration matches master")

    let videoTracks = try await exportedAsset.loadTracks(withMediaType: .video)
    let audioTracks = try await exportedAsset.loadTracks(withMediaType: .audio)
    check(videoTracks.count == 1, "Exported MP4 must have 1 video track")
    check(audioTracks.count == 1, "Exported MP4 must preserve audio track")
    if let audioTrack = audioTracks.first {
        let audioRange = try await audioTrack.load(.timeRange)
        checkApprox(audioRange.duration.seconds, duration, tolerance: 0.2, "Audio track duration stays in sync")
    }

    // Verify actual visual zoom + click ripple via AVAssetImageGenerator
    let generator = AVAssetImageGenerator(asset: exportedAsset)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
    generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)

    let idleFrame = try await generator.image(at: CMTime(seconds: 0.25, preferredTimescale: 600)).image
    let rippleZoomFrame = try await generator.image(at: CMTime(seconds: 1.32, preferredTimescale: 600)).image
    let settledZoomFrame = try await generator.image(at: CMTime(seconds: 2.10, preferredTimescale: 600)).image
    let zoomedOutFrame = try await generator.image(at: CMTime(seconds: 3.90, preferredTimescale: 600)).image

    let idleCrimson = crimsonPixelFraction(in: idleFrame)
    let zoomedCrimson = crimsonPixelFraction(in: settledZoomFrame)
    let zoomedOutCrimson = crimsonPixelFraction(in: zoomedOutFrame)
    let rippleBlueIdle = blueRipplePixelFraction(in: idleFrame)
    let rippleBlueClick = blueRipplePixelFraction(in: rippleZoomFrame)

    print("  E2E visual metrics: idleCrimson=\(String(format: "%.4f", idleCrimson)), zoomedCrimson=\(String(format: "%.4f", zoomedCrimson)), zoomedOutCrimson=\(String(format: "%.4f", zoomedOutCrimson)), rippleBlueClick=\(String(format: "%.4f", rippleBlueClick))")

    check(idleCrimson > 0.03 && idleCrimson < 0.08, "Idle frame should show ~4.8% crimson card (got \(idleCrimson))")
    check(zoomedCrimson > idleCrimson * 2.4, "Zoomed frame (1.8x -> ~3.2x area) must magnify crimson target (got \(zoomedCrimson) vs \(idleCrimson))")
    checkApprox(zoomedOutCrimson, idleCrimson, tolerance: 0.015, "After idle zoom-out, crimson coverage returns to full-frame baseline")
    check(rippleBlueClick > rippleBlueIdle + 0.0005, "Click ripple must be visibly rendered right after mouseDown")

    // Verify HEVC + 1080p resolution policy + optional frame style export
    var framedConfig = RecordingExportConfig.default
    framedConfig.codec = .hevc
    framedConfig.resolution = .p1080
    framedConfig.frameStyle = .framedDefault
    let framedURL = tempDir.appending(path: "framed-hevc.mp4")
    let framedResult = try await RecordingExporter.export(
        masterVideoURL: masterURL,
        eventLogURL: sidecarURL,
        outputURL: framedURL,
        config: framedConfig
    )
    check(fm.fileExists(atPath: framedURL.path(percentEncoded: false)), "Framed HEVC export should succeed")
    check(framedResult.outputSize == CGSize(width: 1280, height: 720), "1080p policy must not upscale 720p source")

    // Verify 4K -> 1080p downscale calculation
    let scaled4K = RecordingExportResolution.p1080.outputSize(for: CGSize(width: 3840, height: 2160))
    check(scaled4K == CGSize(width: 1920, height: 1080), "4K under 1080p policy must downscale to 1920x1080, got \(scaled4K)")

    // Verify F8c live preview builder (`AVPlayerItem.videoComposition`)
    let customSeg = ZoomSegment(startTime: 0.5, endTime: 2.0, zoomLevel: 2.2, focus: .center, source: .manual)
    let preview = try await RecordingVideoCompositionBuilder.makePreviewPlayerItem(
        videoURL: masterURL,
        eventLog: log,
        overrideSegments: [customSeg],
        config: .default
    )
    check(preview.playerItem.videoComposition != nil, "F8c preview AVPlayerItem must have videoComposition attached")
    check(preview.renderPlan.segments == [customSeg], "F8c override segments must bypass auto-planner")

    // Optionally save 3 clean PR screenshots
    if let screenshotDir {
        try fm.createDirectory(at: screenshotDir, withIntermediateDirectories: true)
        try writePNG(idleFrame, to: screenshotDir.appending(path: "01-idle-full-frame.png"))
        try writePNG(rippleZoomFrame, to: screenshotDir.appending(path: "02-click-zoomed-ripple.png"))

        let framedAsset = AVURLAsset(url: framedURL)
        let framedGen = AVAssetImageGenerator(asset: framedAsset)
        framedGen.appliesPreferredTrackTransform = true
        framedGen.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
        framedGen.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
        let framedClickImage = try await framedGen.image(at: CMTime(seconds: 1.32, preferredTimescale: 600)).image
        try writePNG(framedClickImage, to: screenshotDir.appending(path: "03-framed-style-zoomed.png"))
        print("  Saved 3 PR screenshots to \(screenshotDir.path(percentEncoded: false))")
    }
}

// MARK: - 60 s 1080p60 Memory & Cancellation Benchmark

private func testBenchmark60s1080p60AndCancel() async throws {
    print("Running testBenchmark60s1080p60AndCancel (generating 60s 1080p60 synthetic video)...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-f8b-bench-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let width = 1920
    let height = 1080
    let fps = 60
    let duration = 60.0
    let frameCount = Int(duration) * fps

    let masterURL = tempDir.appending(path: "Bench60s.mp4")
    let genStart = ContinuousClock.now
    try await generateSyntheticMP4(
        at: masterURL,
        width: width,
        height: height,
        fps: fps,
        frameCount: frameCount,
        includeAudioTone: true,
        renderWorkspacePattern: true
    )
    let genElapsed = genStart.duration(to: .now)
    print("  Generated 60s 1080p60 master (3,600 frames + audio) in \(genElapsed)")

    // Events: 8 clicks distributed across the 60s recording
    var events: [RecordingEventLog.InputEvent] = []
    var samples: [RecordingEventLog.CursorSample] = []
    for sec in stride(from: 0.0, through: duration, by: 0.25) {
        let x = 300.0 + sin(sec * 0.4) * 500.0 + 660.0
        let y = 200.0 + cos(sec * 0.3) * 300.0 + 340.0
        samples.append(.init(t: sec, x: x, y: y, inside: true))
    }
    for clickIdx in 0..<8 {
        let t = 3.0 + Double(clickIdx) * 7.0
        let x = (clickIdx % 2 == 0) ? 360.0 : 1560.0
        let y = (clickIdx % 3 == 0) ? 240.0 : 810.0
        events.append(.mouseDown(t: t, x: x, y: y, button: .left, clickCount: 1, inside: true))
        events.append(.mouseUp(t: t + 0.1, x: x, y: y, button: .left, inside: true))
    }
    let log = makeTestLog(width: width, height: height, duration: duration, fps: fps, cursorSamples: samples, events: events)
    try RecordingEventLogWriter.write(log, to: RecordingFileNaming.eventsSidecarURL(for: masterURL))

    // 1. Test cancellation mid-export
    let cancelOutput = tempDir.appending(path: "Bench60s-cancelled.mp4")
    let cancelTask = Task { @concurrent in
        try await RecordingExporter.export(
            masterVideoURL: masterURL,
            outputURL: cancelOutput,
            config: .default
        )
    }
    try await Task.sleep(for: .milliseconds(450))
    cancelTask.cancel()
    var didCancelCleanly = false
    do {
        _ = try await cancelTask.value
    } catch RecordingExportError.cancelled {
        didCancelCleanly = true
    } catch is CancellationError {
        didCancelCleanly = true
    }
    check(didCancelCleanly, "Cancelling active 60s export must throw cancellation error")
    check(!fm.fileExists(atPath: cancelOutput.path(percentEncoded: false)), "Cancelled export must not leave output file")
    let leftoverTemps = (try? fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil))?
        .filter { $0.lastPathComponent.hasPrefix(".macsnap-export-") } ?? []
    check(leftoverTemps.isEmpty, "Cancelled export must clean up temporary file (found \(leftoverTemps.count))")

    // 2. Full 60s 1080p60 export + physical memory footprint sampling
    let startMemMB = currentPhysicalFootprintMB()
    let memSamples = Mutex<[(Double, Double)]>([(0.0, startMemMB)])
    let exportStart = ContinuousClock.now
    let result = try await RecordingExporter.export(
        masterVideoURL: masterURL,
        config: .default
    ) { progress in
        memSamples.withLock { samples in
            let lastP = samples.last?.0 ?? -1.0
            if progress - lastP >= 0.15 {
                samples.append((progress, currentPhysicalFootprintMB()))
            }
        }
    }
    let exportElapsed = exportStart.duration(to: .now)
    let endMemMB = currentPhysicalFootprintMB()
    let allMemSamples = memSamples.withLock { samples -> [(Double, Double)] in
        var copy = samples
        copy.append((1.0, endMemMB))
        return copy
    }

    let midSamples = allMemSamples.filter { $0.0 >= 0.25 && $0.0 <= 0.95 }.map(\.1)
    let firstQuarterMem = midSamples.first ?? startMemMB
    let peakMem = allMemSamples.map(\.1).max() ?? endMemMB
    let steadyGrowthMB = (midSamples.last ?? endMemMB) - firstQuarterMem

    print("  60s 1080p60 export finished in \(exportElapsed) -> \(result.outputURL.lastPathComponent)")
    print("  Memory footprint samples (progress -> phys_footprint MB):")
    for (p, mb) in allMemSamples {
        print("    \(String(format: "%3.0f%%", p * 100.0)) -> \(String(format: "%.1f MB", mb))")
    }
    print("  Peak: \(String(format: "%.1f MB", peakMem)), steady-state growth: \(String(format: "%+.1f MB", steadyGrowthMB))")

    check(fm.fileExists(atPath: result.outputURL.path(percentEncoded: false)), "60s 1080p60 export file exists")
    let outAsset = AVURLAsset(url: result.outputURL)
    let outDuration = try await outAsset.load(.duration).seconds
    checkApprox(outDuration, duration, tolerance: 0.25, "60s 1080p60 output duration matches 60s")
    check(peakMem < 600.0, "Peak memory footprint on 60s 1080p60 export should stay bounded (< 600 MB, got \(peakMem) MB)")
    check(steadyGrowthMB < 120.0, "Steady-state memory growth across 60s export should stay bounded (< 120 MB, got \(steadyGrowthMB) MB)")
}

// MARK: - F8b Post-Stop Lifecycle, Move Cleanup, and Event Log Error Tests

private func testPostStopPanelDetachesRunningExport() async throws {
    print("Running testPostStopPanelDetachesRunningExport...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-poststop-detach-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let urlA = tempDir.appending(path: "Session A.mp4")
    let urlB = tempDir.appending(path: "Session B.mp4")
    let outA = tempDir.appending(path: "Session A (zoomed).mp4")

    let firstEntered = Mutex<Bool>(false)
    let firstCancelled = Mutex<Bool>(false)
    let firstContinuation = Mutex<CheckedContinuation<Void, Never>?>(nil)
    let notifications = Mutex<[(String, String)]>([])

    let runnerA: RecordingPostStopModel.ExportRunner = { _, _, _, _, onProgress in
        onProgress(0.25)
        firstEntered.withLock { $0 = true }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                firstContinuation.withLock { $0 = continuation }
            }
        } onCancel: {
            firstCancelled.withLock { $0 = true }
            firstContinuation.withLock { slot in
                let cont = slot
                slot = nil
                return cont
            }?.resume()
        }
        try Task.checkCancellation()
        onProgress(1.0)
        return RecordingExportResult(
            outputURL: outA,
            outputSize: CGSize(width: 1280, height: 720),
            duration: 2.0,
            segmentCount: 1
        )
    }

    let controller = RecordingPostStopController(panelBuilder: { _ in nil })
    controller.present(
        masterVideoURL: urlA,
        eventLog: nil,
        autoStartExport: true,
        defaultConfig: .default,
        exportRunner: runnerA
    ) { title, body in
        notifications.withLock { $0.append((title, body)) }
    }

    while !firstEntered.withLock({ $0 }) {
        await Task.yield()
    }
    check(controller.model?.phase.isExporting == true, "First recording should be actively exporting")

    // Presenting recording B must detach recording A rather than cancelling it.
    controller.present(
        masterVideoURL: urlB,
        eventLog: nil,
        autoStartExport: false,
        defaultConfig: .default
    )

    check(controller.model?.masterVideoURL == urlB, "Active panel model should switch to second recording")
    check(controller.detachedExportCount == 1, "Running first export should be detached, not cancelled")
    check(!firstCancelled.withLock({ $0 }), "Presenting second recording must not cancel running first export")

    // Release first export and verify it completes detached and posts its notification.
    firstContinuation.withLock { slot in
        let cont = slot
        slot = nil
        return cont
    }?.resume()

    let deadline = ContinuousClock.now + .seconds(2)
    while controller.detachedExportCount > 0 && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }

    check(controller.detachedExportCount == 0, "Detached export should be released once finished")
    check(controller.model?.masterVideoURL == urlB, "Second panel model must stay intact after detached export finishes")
    let posted = notifications.withLock { $0 }
    check(posted.contains(where: { $0.0 == "Auto-zoom export ready" && $0.1 == outA.lastPathComponent }),
          "Detached export must post completion notification (got \(posted))")

    controller.dismiss()
}

private func testPostStopStaleExportTaskCannotResetState() async throws {
    print("Running testPostStopStaleExportTaskCannotResetState...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-poststop-gen-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let masterURL = tempDir.appending(path: "Demo Clip.mp4")
    let secondOutURL = tempDir.appending(path: "Demo Clip (zoomed).mp4")

    let callCounter = Mutex<Int>(0)
    let firstEntered = Mutex<Bool>(false)
    let secondEntered = Mutex<Bool>(false)
    let firstContinuation = Mutex<CheckedContinuation<Void, Never>?>(nil)
    let secondContinuation = Mutex<CheckedContinuation<Void, Never>?>(nil)

    let runner: RecordingPostStopModel.ExportRunner = { _, _, _, _, onProgress in
        let invocation = callCounter.withLock { count -> Int in
            count += 1
            return count
        }

        if invocation == 1 {
            firstEntered.withLock { $0 = true }
            // Deliberately wait until resumed AFTER cancelExport() + second startExport().
            await withCheckedContinuation { continuation in
                firstContinuation.withLock { $0 = continuation }
            }
            onProgress(0.95)
            throw RecordingExportError.cancelled
        } else {
            secondEntered.withLock { $0 = true }
            onProgress(0.42)
            await withCheckedContinuation { continuation in
                secondContinuation.withLock { $0 = continuation }
            }
            onProgress(1.0)
            return RecordingExportResult(
                outputURL: secondOutURL,
                outputSize: CGSize(width: 640, height: 360),
                duration: 1.5,
                segmentCount: 1
            )
        }
    }

    let model = RecordingPostStopModel(
        masterVideoURL: masterURL,
        eventLog: nil,
        defaultConfig: .default,
        exportRunner: runner,
        notify: { _, _ in },
        shouldShowCompletionNotification: { false },
        onDismiss: {}
    )

    model.startExport()
    while !firstEntered.withLock({ $0 }) {
        await Task.yield()
    }

    model.cancelExport()
    check(model.phase == .ready, "cancelExport should transition back to .ready")

    model.startExport()
    while !secondEntered.withLock({ $0 }) {
        await Task.yield()
    }
    let progressDeadline = ContinuousClock.now + .seconds(1)
    while model.phase != .exporting(progress: 0.42) && ContinuousClock.now < progressDeadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    check(model.phase == .exporting(progress: 0.42), "Second export should report progress 0.42, got \(model.phase)")

    // Let the cancelled first export finish late: it must NOT reset phase or overwrite progress.
    firstContinuation.withLock { slot in
        let cont = slot
        slot = nil
        return cont
    }?.resume()
    try await Task.sleep(for: .milliseconds(40))

    check(model.phase == .exporting(progress: 0.42),
          "Stale cancelled export finishing late must not reset newer export state (got \(model.phase))")

    // Now finish the second export and confirm it completes cleanly.
    secondContinuation.withLock { slot in
        let cont = slot
        slot = nil
        return cont
    }?.resume()
    let completeDeadline = ContinuousClock.now + .seconds(2)
    while model.phase.isExporting && ContinuousClock.now < completeDeadline {
        try await Task.sleep(for: .milliseconds(10))
    }

    if case let .completed(result) = model.phase {
        check(result.outputURL == secondOutURL, "Second export should complete with its own result")
    } else {
        check(false, "Expected second export to reach .completed, got \(model.phase)")
    }
}

private func testExporterMoveFailureCleanupAndRetry() async throws {
    print("Running testExporterMoveFailureCleanupAndRetry...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-move-cleanup-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let masterURL = tempDir.appending(path: "Short Clip.mp4")
    try await generateSyntheticMP4(at: masterURL, width: 320, height: 180, fps: 30, frameCount: 15)
    let log = makeTestLog(width: 320, height: 180, duration: 0.5, fps: 30)
    try RecordingEventLogWriter.write(log, to: RecordingFileNaming.eventsSidecarURL(for: masterURL))

    func tempFilesInFolder() -> [URL] {
        (try? fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil))?
            .filter { $0.lastPathComponent.hasPrefix(".macsnap-export-") } ?? []
    }

    // 1. Always-failing mover: throws exportFailed and deletes hidden temp file.
    let failAttemptCount = Mutex<Int>(0)
    do {
        _ = try await RecordingExporter.export(
            masterVideoURL: masterURL,
            config: .default,
            fileMover: .init { _, _ in
                failAttemptCount.withLock { $0 += 1 }
                throw CocoaError(.fileWriteNoPermission)
            }
        )
        check(false, "Export with always-failing moveItem must throw")
    } catch RecordingExportError.exportFailed {
        check(true, "Always-failing moveItem threw RecordingExportError.exportFailed")
    } catch {
        check(false, "Expected RecordingExportError.exportFailed, got \(error)")
    }
    check(failAttemptCount.withLock { $0 } > 1, "Auto-named export should retry with next free name before failing")
    check(tempFilesInFolder().isEmpty, "Failed moveItem must remove hidden temp file (found \(tempFilesInFolder().count))")

    // 2. Transient collision on attempt 1: retries with next free name and succeeds cleanly.
    let retryAttemptCount = Mutex<Int>(0)
    let retryResult = try await RecordingExporter.export(
        masterVideoURL: masterURL,
        config: .default,
        fileMover: .init { src, dst in
            let attempt = retryAttemptCount.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                throw CocoaError(.fileWriteFileExists)
            }
            try FileManager.default.moveItem(at: src, to: dst)
        }
    )
    check(retryAttemptCount.withLock { $0 } == 2, "Transient collision should succeed on second attempt")
    check(retryResult.outputURL.lastPathComponent == "Short Clip (zoomed) 2.mp4",
          "Retry should pick next free name 'Short Clip (zoomed) 2.mp4', got \(retryResult.outputURL.lastPathComponent)")
    check(fm.fileExists(atPath: retryResult.outputURL.path(percentEncoded: false)), "Retried export file must exist")
    check(tempFilesInFolder().isEmpty, "Successful retry must leave no hidden temp files")

    // 3. Explicit outputURL pre-created as a conflicting directory: fails cleanly and removes temp file.
    let conflictingDirURL = tempDir.appending(path: "Conflicting Target.mp4", directoryHint: .isDirectory)
    try fm.createDirectory(at: conflictingDirURL, withIntermediateDirectories: true)
    do {
        _ = try await RecordingExporter.export(
            masterVideoURL: masterURL,
            outputURL: conflictingDirURL,
            config: .default
        )
        check(false, "Export onto a conflicting directory must throw")
    } catch RecordingExportError.exportFailed {
        check(true, "Export onto conflicting directory threw RecordingExportError.exportFailed")
    } catch {
        check(false, "Expected RecordingExportError.exportFailed for conflicting directory, got \(error)")
    }
    var isDir: ObjCBool = false
    check(fm.fileExists(atPath: conflictingDirURL.path(percentEncoded: false), isDirectory: &isDir) && isDir.boolValue,
          "Pre-existing conflicting directory must not be deleted")
    check(tempFilesInFolder().isEmpty, "Conflicting directory failure must remove hidden temp file")
}

private func testExporterEventLogErrorsAndWarnings() async throws {
    print("Running testExporterEventLogErrorsAndWarnings...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-events-errors-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let masterURL = tempDir.appending(path: "Capture Clip.mp4")
    try await generateSyntheticMP4(at: masterURL, width: 320, height: 180, fps: 30, frameCount: 15)
    let sidecarURL = RecordingFileNaming.eventsSidecarURL(for: masterURL)

    // 1. Future schema version (v99) -> exporter must throw unsupportedSchemaVersion (not silently succeed).
    try Data(#"{"schemaVersion": 99}"#.utf8).write(to: sidecarURL)
    do {
        _ = try await RecordingExporter.export(masterVideoURL: masterURL, config: .default)
        check(false, "Future schemaVersion events.json must throw instead of silently exporting")
    } catch let error as RecordingExportError {
        check(
            error == .eventLogUnsupportedSchemaVersion(found: 99, maxSupported: RecordingEventLog.currentSchemaVersion),
            "Unexpected error for v99 sidecar: \(error)"
        )
    } catch {
        check(false, "Expected RecordingExportError for v99 sidecar, got \(error)")
    }

    // Post-stop model must surface .eventLogError on metadata prep AND on startExport().
    let v99Model = RecordingPostStopModel(
        masterVideoURL: masterURL,
        eventLog: nil,
        defaultConfig: .default,
        notify: { _, _ in },
        shouldShowCompletionNotification: { false },
        onDismiss: {}
    )
    v99Model.prepareMetadata()
    await v99Model.waitForPreparation()
    if case let .eventLogError(message) = v99Model.phase {
        check(message.localizedStandardContains("99"), "Post-stop panel should explain unsupported v99 schema: \(message)")
    } else {
        check(false, "Post-stop panel must enter .eventLogError for v99 sidecar, got \(v99Model.phase)")
    }

    // Explicit user opt-in ("Export Without Them") succeeds with warning populated.
    v99Model.startExport(allowWithoutEventLog: true)
    let optInDeadline = ContinuousClock.now + .seconds(15)
    while v99Model.phase.isExporting && ContinuousClock.now < optInDeadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    if case let .completed(result) = v99Model.phase {
        check(result.warning == RecordingExporter.unreadableEventLogFallbackWarning,
              "Opt-in plain export should include unreadable-events warning")
        check(fm.fileExists(atPath: result.outputURL.path(percentEncoded: false)), "Opt-in plain export file must exist")
    } else {
        check(false, "Opt-in plain export should complete, got \(v99Model.phase)")
    }

    // 2. Corrupt JSON in .events.json -> exporter throws eventLogUnreadable (not silent success).
    try Data("{corrupt json".utf8).write(to: sidecarURL)
    do {
        _ = try await RecordingExporter.export(masterVideoURL: masterURL, config: .default)
        check(false, "Corrupt events.json must throw instead of silently exporting")
    } catch RecordingExportError.eventLogUnreadable {
        check(true, "Corrupt events.json threw RecordingExportError.eventLogUnreadable")
    } catch {
        check(false, "Expected RecordingExportError.eventLogUnreadable for corrupt JSON, got \(error)")
    }

    // 3. Missing .events.json -> allowed to export plain, with a clear warning surfaced.
    try fm.removeItem(at: sidecarURL)
    let missingModel = RecordingPostStopModel(
        masterVideoURL: masterURL,
        eventLog: nil,
        defaultConfig: .default,
        notify: { _, _ in },
        shouldShowCompletionNotification: { false },
        onDismiss: {}
    )
    missingModel.prepareMetadata()
    await missingModel.waitForPreparation()
    check(missingModel.phase == .ready, "Missing sidecar should stay .ready with a warning")
    check(missingModel.eventLogWarning != nil, "Missing sidecar must populate eventLogWarning")

    let missingResult = try await RecordingExporter.export(masterVideoURL: masterURL, config: .default)
    check(missingResult.warning == RecordingExporter.missingEventLogWarning,
          "Missing sidecar export must return missingEventLogWarning")
    check(fm.fileExists(atPath: missingResult.outputURL.path(percentEncoded: false)),
          "Missing sidecar plain export must produce output file")
}

// MARK: - F8a Synthetic Video & Library Integration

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
        let args = Array(CommandLine.arguments.dropFirst())
        let runBenchmark = args.contains("--benchmark")
        var screenshotDir: URL?
        if let flagIndex = args.firstIndex(of: "--save-screenshots"), flagIndex + 1 < args.count {
            screenshotDir = URL(filePath: args[flagIndex + 1], directoryHint: .isDirectory)
        }

        do {
            try testEventLogSchemaAndPrivacy()
            try testEventLogSchemaVersionValidation()
            testCoordinateMapping()
            testTimestampAlignmentAndWriter()
            testFileNaming()
            try testZoomPlanner()
            testCameraSpringAndDeadZone()
            testCursorTimeline()
            await testSessionBridgeA3AndA4()
            try await testCoordinatorA1A2A4StateMachine()
            try await testPostStopPanelDetachesRunningExport()
            try await testPostStopStaleExportTaskCannotResetState()
            try await testExporterMoveFailureCleanupAndRetry()
            try await testExporterEventLogErrorsAndWarnings()
            try await testEndToEndAutoZoomExport(screenshotDir: screenshotDir)
            try await testSyntheticVideoAndLibraryIntegration()
            if runBenchmark {
                try await testBenchmark60s1080p60AndCancel()
            }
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
