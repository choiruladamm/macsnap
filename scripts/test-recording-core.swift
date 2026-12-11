import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreGraphics
import CoreImage
import CoreMedia
import CoreText
import CoreVideo
import Darwin
import Foundation
import ImageIO
import ScreenCaptureKit
import SwiftUI
import Synchronization
import UniformTypeIdentifiers
import VideoToolbox

// Standalone verification harness for F8a recording core, F8b auto-zoom planner/camera/cursor/export,
// and Library video integration.
//
// Run unit + offline E2E export tests:
//   ./scripts/run-recording-core-tests.sh
//
// Also run 60s 1080p60 memory/cancel benchmark and/or export PR screenshot frames:
//   ./scripts/run-recording-core-tests.sh --benchmark --save-screenshots docs/screenshots/recording-f8b
// Export speed only (#106; 30 s 2940x1912@60 at source and 1080p). Set MACSNAP_TESTS_OPTIMIZE=1 for -O:
//   MACSNAP_TESTS_OPTIMIZE=1 ./scripts/run-recording-core-tests.sh --export-speed-only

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
    renderWorkspacePattern: Bool = false,
    renderMovingBand: Bool = false,
    colorProperties: [String: String]? = nil,
    renderColorBars: Bool = false,
    fullRange: Bool = false
) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    var videoSettings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: max(2_000_000, width * height * 3),
            AVVideoMaxKeyFrameIntervalKey: fps,
        ],
    ]
    if let colorProperties {
        videoSettings[AVVideoColorPropertiesKey] = colorProperties
    }
    let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
    videoInput.expectsMediaDataInRealTime = false

    // Full range: frames are drawn as BGRA, then converted to 420f so the encoder writes full-range YCbCr.
    let sourceAttributes: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
    ]
    var fullRangeTransfer: VTPixelTransferSession?
    var bgraPool: CVPixelBufferPool?
    if fullRange {
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &fullRangeTransfer)
        if let fullRangeTransfer {
            VTSessionSetProperty(fullRangeTransfer, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        }
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ] as CFDictionary, &bgraPool)
    }
    defer { if let fullRangeTransfer { VTPixelTransferSessionInvalidate(fullRangeTransfer) } }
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
        if renderColorBars {
            renderSaturatedColorBars(into: &baseImageBytes, width: width, height: height, bytesPerRow: baseBytesPerRow)
        }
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
    var didFinishVideo = false
    var didFinishAudio = audioInput == nil
    let stallClock = ContinuousClock()
    var lastProgress = stallClock.now

    // Interleave video and audio appends so AVAssetWriter never stalls waiting on one track.
    while !didFinishVideo || !didFinishAudio {
        var didWork = false
        if writer.status == .failed {
            throw writer.error ?? NSError(domain: "SyntheticVideo", code: 11, userInfo: [NSLocalizedDescriptionKey: "Writer failed"])
        }

        if !didFinishVideo && videoInput.isReadyForMoreMediaData {
            if nextVideoFrame < frameCount {
                autoreleasepool {
                    var pixelBufferOut: CVPixelBuffer?
                    let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, bgraPool ?? pool, &pixelBufferOut)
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
                                // Optional bright band that jumps three tenths across per frame, so adjacent
                                // frames look clearly different in a zoomed filmstrip (a one-tenth step roughly
                                // matches the tile step and reads as a static stripe pattern).
                                let bandWidth = max(1, width / 10)
                                let bandMinX = ((nextVideoFrame * 3) % 10) * bandWidth
                                for y in 0..<height {
                                    let rowStart = y * dstBytesPerRow
                                    for x in 0..<width {
                                        let offset = rowStart + x * 4
                                        let inBand = renderMovingBand && x >= bandMinX && x < bandMinX + bandWidth
                                        dst[offset + 0] = inBand ? 70 : shade
                                        dst[offset + 1] = inBand ? 200 : 120
                                        dst[offset + 2] = inBand ? 250 : 200
                                        dst[offset + 3] = 255
                                    }
                                }
                            }
                        }
                        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
                        let pts = CMTime(value: CMTimeValue(nextVideoFrame), timescale: CMTimeScale(fps))
                        var frame: CVPixelBuffer? = pixelBuffer
                        if let fullRangeTransfer {
                            var yuv: CVPixelBuffer?
                            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &yuv)
                            if let yuv, VTPixelTransferSessionTransferImage(fullRangeTransfer, from: pixelBuffer, to: yuv) == noErr {
                                frame = yuv
                            } else {
                                frame = nil
                            }
                        }
                        if let frame {
                            _ = adaptor.append(frame, withPresentationTime: pts)
                        }
                    }
                }
                nextVideoFrame += 1
            } else {
                videoInput.markAsFinished()
                didFinishVideo = true
            }
            didWork = true
        }

        if !didFinishAudio,
           let audioInput,
           audioInput.isReadyForMoreMediaData {
            if nextAudioSample < totalAudioSamples, let formatDesc = audioFormatDesc {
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
            } else {
                audioInput.markAsFinished()
                didFinishAudio = true
            }
            didWork = true
        }

        if didWork {
            lastProgress = stallClock.now
        } else {
            // Fail instead of hanging the whole run when the writer stops accepting data.
            if stallClock.now - lastProgress > .seconds(15) {
                writer.cancelWriting()
                throw NSError(domain: "SyntheticVideo", code: 12, userInfo: [NSLocalizedDescriptionKey:
                    "Synthetic MP4 writer stalled for 15 s (video \(nextVideoFrame)/\(frameCount), audio \(nextAudioSample)/\(totalAudioSamples)) at \(url.lastPathComponent)"])
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    let endTime = CMTime(value: CMTimeValue(frameCount), timescale: CMTimeScale(fps))
    writer.endSession(atSourceTime: endTime)
    await writer.finishWriting()
    if writer.status != .completed {
        throw writer.error ?? NSError(domain: "SyntheticVideo", code: 6)
    }
}

/// Draws a clean macOS-style synthetic workspace canvas with 4 distinctly colored quadrant cards
/// so both human visual inspection and automated pixel-coverage assertions are unmistakable.
/// Saturated bars (top 45%) and a red→blue gradient (bottom 20%) over the workspace pattern, so color
/// handling changes show up on flat saturated areas (#106 review: cyan and yellow-green shifted).
private func renderSaturatedColorBars(into bytes: inout [UInt8], width: Int, height: Int, bytesPerRow: Int) {
    let bars: [(r: UInt8, g: UInt8, b: UInt8)] = [
        (255, 0, 0), (0, 255, 0), (0, 0, 255), (0, 255, 255),
        (255, 0, 255), (255, 255, 0), (160, 230, 44), (255, 140, 0),
    ]
    let barsBottom = Int(Double(height) * 0.45)
    for y in 0..<barsBottom {
        let row = y * bytesPerRow
        for x in 0..<width {
            let bar = bars[min(bars.count - 1, x * bars.count / width)]
            let off = row + x * 4
            bytes[off] = bar.b
            bytes[off + 1] = bar.g
            bytes[off + 2] = bar.r
            bytes[off + 3] = 255
        }
    }
    let gradientTop = Int(Double(height) * 0.8)
    for y in gradientTop..<height {
        let row = y * bytesPerRow
        for x in 0..<width {
            let t = Double(x) / Double(max(1, width - 1))
            let off = row + x * 4
            bytes[off] = UInt8((255.0 * t).rounded())
            bytes[off + 1] = 0
            bytes[off + 2] = UInt8((255.0 * (1.0 - t)).rounded())
            bytes[off + 3] = 255
        }
    }
}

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

// MARK: - Issue #119: Library live refresh

private final class LibraryRefreshProbe {
    var scans: [[String]] = []
    var isFirstScanHeld = false
    var events = 0
    var gate: CheckedContinuation<Void, Never>?
    var tailRequest: Task<Void, Never>?
    var didGiveUp = false
}

/// Polls `condition` on the main actor until it holds or `timeout` passes.
private func waitUntil(timeout: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while !condition() {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

private func testLibraryReloadCoalescerIssue119() async throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appending(path: "macsnap-library-refresh-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: folder) }
    try writeTinyPNG(at: folder.appending(path: "Quarterly report.png"))

    let coalescer = ReloadCoalescer()
    let probe = LibraryRefreshProbe()
    let scan: @MainActor () async -> Void = {
        let names = await LibraryScanner.scan(folder: folder).map(\.url.lastPathComponent).sorted()
        if probe.scans.isEmpty {
            // Hold the first scan open after it listed the folder, so later requests land mid-scan.
            await withCheckedContinuation { continuation in
                probe.gate = continuation
                probe.isFirstScanHeld = true
            }
        }
        probe.scans.append(names)
    }

    let first = Task { await coalescer.run(followUpIfBusy: false, scan) }
    check(await waitUntil { probe.isFirstScanHeld }, "#119: first scan should reach its hold point")

    // A new file lands after the first scan listed the folder; three forced requests and one plain one arrive mid-scan.
    try writeTinyPNG(at: folder.appending(path: "Site visit notes.png"))
    let busyRequests = (0..<3).map { _ in Task { await coalescer.run(followUpIfBusy: true, scan) } }
    let plainRequest = Task { await coalescer.run(followUpIfBusy: false, scan) }
    try? await Task.sleep(for: .milliseconds(50))
    probe.gate?.resume()
    probe.gate = nil

    await first.value
    for request in busyRequests { await request.value }
    await plainRequest.value

    check(probe.scans.count == 2, "#119: requests during one scan coalesce into exactly one follow-up scan (got \(probe.scans.count) scans)")
    check(probe.scans.first == ["Quarterly report.png"], "#119: first scan predates the new file (got \(probe.scans.first ?? []))")
    check(probe.scans.last == ["Quarterly report.png", "Site visit notes.png"], "#119: follow-up scan sees the file created mid-scan (got \(probe.scans.last ?? []))")

    // An idle coalescer runs a single scan per request, with no leftover follow-up.
    await coalescer.run(followUpIfBusy: true, scan)
    check(probe.scans.count == 3, "#119: idle request runs exactly one scan (got \(probe.scans.count))")

    // Requests that don't ask for a follow-up just join the running scan.
    probe.scans = []
    let slow: @MainActor () async -> Void = {
        try? await Task.sleep(for: .milliseconds(100))
        probe.scans.append([])
    }
    let joinA = Task { await coalescer.run(followUpIfBusy: false, slow) }
    try? await Task.sleep(for: .milliseconds(20))
    let joinB = Task { await coalescer.run(followUpIfBusy: false, slow) }
    await joinA.value
    await joinB.value
    check(probe.scans.count == 1, "#119: plain requests during a scan don't add a scan (got \(probe.scans.count))")

    // Scan tail: a forced request queued in the scan's last synchronous step runs after the scan's own
    // loop check but before the first caller resumes. It must start a new scan, not join the finished one.
    probe.scans = []
    func tail() async {
        let names = await LibraryScanner.scan(folder: folder).map(\.url.lastPathComponent).sorted()
        probe.scans.append(names)
        if probe.scans.count == 1 {
            try? writeTinyPNG(at: folder.appending(path: "Budget summary.png"))
            probe.tailRequest = Task { await coalescer.run(followUpIfBusy: true, tail) }
        }
    }
    await coalescer.run(followUpIfBusy: false, tail)
    await probe.tailRequest?.value
    check(probe.scans.count == 2, "#119: a forced request at the scan tail runs one more scan (got \(probe.scans.count))")
    check(probe.scans.last?.contains("Budget summary.png") == true, "#119: the tail scan sees the file written at the end of the previous scan")

    // A cancelled run doesn't clear the run that replaced it.
    probe.scans = []
    let stale = Task { await coalescer.run(followUpIfBusy: false, slow) }
    try? await Task.sleep(for: .milliseconds(20))
    coalescer.cancel()
    let replacement = Task { await coalescer.run(followUpIfBusy: false, slow) }
    try? await Task.sleep(for: .milliseconds(20))
    await stale.value
    let joiner = Task { await coalescer.run(followUpIfBusy: false, slow) }
    await replacement.value
    await joiner.value
    check(probe.scans.count == 2, "#119: after cancel, a join attaches to the replacement run (got \(probe.scans.count))")
}

private func testLibraryFolderWatcherIssue119() async throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appending(path: "macsnap-library-watch-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: folder) }

    let probe = LibraryRefreshProbe()
    guard let changes = LibraryFolderWatcher.changes(in: folder, debounce: .milliseconds(150)) else {
        check(false, "#119: watcher should open an existing folder")
        return
    }
    let watcher = Task {
        for await _ in changes {
            probe.events += 1
        }
    }
    try? await Task.sleep(for: .milliseconds(50))

    try writeTinyPNG(at: folder.appending(path: "Quarterly report.png"))
    check(await waitUntil { probe.events >= 1 }, "#119: a file written into the watched folder triggers a change")

    // A burst of writes (export temp file, rename, sidecar) collapses into one change.
    try? await Task.sleep(for: .milliseconds(300))
    let before = probe.events
    try Data("draft".utf8).write(to: folder.appending(path: "Site walkthrough.mp4.tmp"))
    try fm.moveItem(at: folder.appending(path: "Site walkthrough.mp4.tmp"), to: folder.appending(path: "Site walkthrough.mp4"))
    try Data("{}".utf8).write(to: folder.appending(path: "Site walkthrough.events.json"), options: .atomic)
    try writeTinyPNG(at: folder.appending(path: "Floor plan.png"))
    try? await Task.sleep(for: .milliseconds(600))
    check(probe.events - before == 1, "#119: a burst of folder writes debounces to one change (got \(probe.events - before))")

    // Growing an existing file doesn't change the folder's entries, so it doesn't fire.
    let growing = try FileHandle(forWritingTo: folder.appending(path: "Site walkthrough.mp4"))
    try growing.seekToEnd()
    try growing.write(contentsOf: Data(repeating: 0, count: 4096))
    try growing.close()
    try? await Task.sleep(for: .milliseconds(400))
    check(probe.events - before == 1, "#119: appending to an existing file doesn't trigger a rescan (got \(probe.events - before))")

    // Ending iteration stops the watch: later writes produce nothing.
    watcher.cancel()
    await watcher.value
    let afterCancel = probe.events
    try writeTinyPNG(at: folder.appending(path: "Budget summary.png"))
    try? await Task.sleep(for: .milliseconds(400))
    check(probe.events == afterCancel, "#119: no changes are delivered after the watcher is cancelled")

    // A folder that can't be opened gives no stream, and `watch` gives up after a few spaced retries.
    let missing = folder.appending(path: "Missing", directoryHint: .isDirectory)
    check(LibraryFolderWatcher.changes(in: missing) == nil, "#119: a missing folder can't be watched")
    let gaveUp = Task { await LibraryFolderWatcher.watch(missing, retryDelay: .milliseconds(10)) { probe.events += 1 } }
    let giveUpProbe = Task { await gaveUp.value; probe.didGiveUp = true }
    check(await waitUntil(timeout: .seconds(2)) { probe.didGiveUp }, "#119: watching a missing folder stops instead of spinning")
    gaveUp.cancel()
    giveUpProbe.cancel()

    // The save folder is moved away and a new one is created at the same path: the watch follows the path.
    let movedAway = fm.temporaryDirectory.appending(path: "macsnap-library-moved-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? fm.removeItem(at: movedAway) }
    let replaced = Task {
        await LibraryFolderWatcher.watch(folder, debounce: .milliseconds(100), retryDelay: .milliseconds(50)) {
            probe.events += 1
        }
    }
    try? await Task.sleep(for: .milliseconds(50))
    let beforeMove = probe.events
    try fm.moveItem(at: folder, to: movedAway)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    check(await waitUntil { probe.events > beforeMove }, "#119: moving the watched folder away triggers a refresh")
    try? await Task.sleep(for: .milliseconds(200))
    let beforeWrite = probe.events
    try writeTinyPNG(at: folder.appending(path: "Inspection checklist.png"))
    check(await waitUntil { probe.events > beforeWrite }, "#119: a folder recreated at the same path is still watched")
    replaced.cancel()
    await replaced.value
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

    // F8d: startWithTimeout covers hung beginCapture() (stream.startCapture)
    do {
        let hungBridge = ScreenRecordingSessionBridge(onUnexpectedFailure: { _ in })
        let pendingCont = Mutex<CheckedContinuation<Void, Never>?>(nil)
        defer {
            pendingCont.withLock { cont in
                let c = cont
                cont = nil
                return c
            }?.resume()
        }
        let startClock = ContinuousClock()
        let t0 = startClock.now
        do {
            try await ScreenRecordingSession.startWithTimeout(timeout: .milliseconds(70), bridge: hungBridge) {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    // Held unresumed until after startWithTimeout times out to simulate a hung startCapture().
                    pendingCont.withLock { $0 = continuation }
                }
            }
            check(false, "F8d: startWithTimeout must throw startTimedOut when beginCapture hangs")
        } catch let error as ScreenRecordingSessionError {
            check(error == .startTimedOut, "F8d: Expected startTimedOut for hung beginCapture, got \(error)")
        } catch {
            check(false, "F8d: Expected ScreenRecordingSessionError.startTimedOut, got \(error)")
        }
        let elapsed = t0.duration(to: startClock.now)
        check(elapsed >= .milliseconds(50) && elapsed < .seconds(1), "F8d: Hung beginCapture timeout resolved promptly (got \(elapsed))")
    }

    // F8d: startWithTimeout enforces a SINGLE shared timeout across beginCapture + waitForStart
    do {
        let combinedBridge = ScreenRecordingSessionBridge(onUnexpectedFailure: { _ in })
        let startClock = ContinuousClock()
        let t0 = startClock.now
        do {
            try await ScreenRecordingSession.startWithTimeout(timeout: .milliseconds(100), bridge: combinedBridge) {
                try? await Task.sleep(for: .milliseconds(55))
            }
            check(false, "F8d: Combined slow beginCapture + pending waitForStart must time out")
        } catch let error as ScreenRecordingSessionError {
            check(error == .startTimedOut, "F8d: Expected startTimedOut on combined slow start, got \(error)")
        } catch {
            check(false, "F8d: Expected startTimedOut, got \(error)")
        }
        let elapsed = t0.duration(to: startClock.now)
        check(elapsed >= .milliseconds(80) && elapsed < .milliseconds(160), "F8d: Shared timeout must NOT double-wait (got \(elapsed))")
    }

    // F8d: startWithTimeout responds immediately to task cancellation while beginCapture hangs
    do {
        let cancelStartBridge = ScreenRecordingSessionBridge(onUnexpectedFailure: { _ in })
        let pendingCont = Mutex<CheckedContinuation<Void, Never>?>(nil)
        defer {
            pendingCont.withLock { cont in
                let c = cont
                cont = nil
                return c
            }?.resume()
        }
        let task = Task {
            try await ScreenRecordingSession.startWithTimeout(timeout: .seconds(5), bridge: cancelStartBridge) {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    pendingCont.withLock { $0 = continuation }
                }
            }
        }
        try? await Task.sleep(for: .milliseconds(25))
        task.cancel()
        do {
            try await task.value
            check(false, "F8d: Cancelled startWithTimeout must throw CancellationError")
        } catch is CancellationError {
            check(true, "F8d: Cancelled startWithTimeout threw CancellationError promptly")
        } catch {
            check(false, "F8d: Expected CancellationError, got \(error)")
        }
    }

    // F8d: startWithTimeout propagates beginCapture error immediately
    do {
        let errBridge = ScreenRecordingSessionBridge(onUnexpectedFailure: { _ in })
        let sentinel = NSError(domain: "StreamStartFailed", code: -101)
        do {
            try await ScreenRecordingSession.startWithTimeout(timeout: .seconds(5), bridge: errBridge) {
                throw sentinel
            }
            check(false, "F8d: beginCapture error must propagate")
        } catch let error as NSError {
            check(error.domain == sentinel.domain && error.code == sentinel.code, "F8d: beginCapture error propagated accurately")
        }
    }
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
            countdownDuration: { .off },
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
            countdownDuration: { .off },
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
            countdownDuration: { .off },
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
            countdownDuration: { .off },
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
            countdownDuration: { .off },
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
            countdownDuration: { .off },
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

    // F8d: Window resized narrower (pillarboxed horizontally in 800x600 video)
    // Window is 200x300 pt -> scale = min(800/200, 600/300) = 2.0 -> 400x600 content centered at x=[200, 600], y=[0, 600]
    windowMapper.sourceFrameCG = CGRect(x: 300, y: 200, width: 200, height: 300)
    let pillarRect = windowMapper.contentRectInVideo
    checkApprox(Double(pillarRect.origin.x), 200, "Pillarboxed contentRect origin X")
    checkApprox(Double(pillarRect.origin.y), 0, "Pillarboxed contentRect origin Y")
    checkApprox(Double(pillarRect.width), 400, "Pillarboxed contentRect width")
    checkApprox(Double(pillarRect.height), 600, "Pillarboxed contentRect height")

    let pillarTopLeft = windowMapper.mapCGPoint(CGPoint(x: 300, y: 200))
    checkApprox(pillarTopLeft.x, 200, "Pillarboxed top-left X")
    checkApprox(pillarTopLeft.y, 0, "Pillarboxed top-left Y")
    check(pillarTopLeft.insideFrame, "Pillarboxed top-left inside")

    let pillarCenter = windowMapper.mapCGPoint(CGPoint(x: 400, y: 350))
    checkApprox(pillarCenter.x, 400, "Pillarboxed center X")
    checkApprox(pillarCenter.y, 300, "Pillarboxed center Y")
    check(pillarCenter.insideFrame, "Pillarboxed center inside")

    let pillarBottomRight = windowMapper.mapCGPoint(CGPoint(x: 500, y: 500))
    checkApprox(pillarBottomRight.x, 600, "Pillarboxed bottom-right X")
    checkApprox(pillarBottomRight.y, 600, "Pillarboxed bottom-right Y")
    check(pillarBottomRight.insideFrame, "Pillarboxed bottom-right inside")

    // Point to the left of the resized window falls inside [0, 800] video pixels (x=150) but outside the window
    let pillarOutsideLeft = windowMapper.mapCGPoint(CGPoint(x: 275, y: 350))
    checkApprox(pillarOutsideLeft.x, 150, "Point in left pillarbox maps to video X=150")
    check(!pillarOutsideLeft.insideFrame, "Point in left pillarbox must report insideFrame == false")

    // F8d: Window resized wider/shorter (letterboxed vertically in 800x600 video)
    // Window is 400x150 pt -> scale = min(800/400, 600/150) = 2.0 -> 800x300 content centered at x=[0, 800], y=[150, 450]
    windowMapper.sourceFrameCG = CGRect(x: 100, y: 100, width: 400, height: 150)
    let letterboxRect = windowMapper.contentRectInVideo
    checkApprox(Double(letterboxRect.origin.x), 0, "Letterboxed contentRect origin X")
    checkApprox(Double(letterboxRect.origin.y), 150, "Letterboxed contentRect origin Y")
    checkApprox(Double(letterboxRect.width), 800, "Letterboxed contentRect width")
    checkApprox(Double(letterboxRect.height), 300, "Letterboxed contentRect height")

    let letterboxTopLeft = windowMapper.mapCGPoint(CGPoint(x: 100, y: 100))
    checkApprox(letterboxTopLeft.x, 0, "Letterboxed top-left X")
    checkApprox(letterboxTopLeft.y, 150, "Letterboxed top-left Y")
    check(letterboxTopLeft.insideFrame, "Letterboxed top-left inside")

    let letterboxBottomRight = windowMapper.mapCGPoint(CGPoint(x: 500, y: 250))
    checkApprox(letterboxBottomRight.x, 800, "Letterboxed bottom-right X")
    checkApprox(letterboxBottomRight.y, 450, "Letterboxed bottom-right Y")
    check(letterboxBottomRight.insideFrame, "Letterboxed bottom-right inside")

    let letterboxOutsideTop = windowMapper.mapCGPoint(CGPoint(x: 300, y: 80))
    checkApprox(letterboxOutsideTop.y, 110, "Point in top letterbox maps to video Y=110")
    check(!letterboxOutsideTop.insideFrame, "Point in top letterbox must report insideFrame == false")

    // F8d: Uniformly shrunk window (200x150 pt -> scales up 4x to fill 800x600 with zero offset)
    windowMapper.sourceFrameCG = CGRect(x: 50, y: 50, width: 200, height: 150)
    let shrunkCenter = windowMapper.mapCGPoint(CGPoint(x: 150, y: 125))
    checkApprox(shrunkCenter.x, 400, "Uniformly shrunk window center X")
    checkApprox(shrunkCenter.y, 300, "Uniformly shrunk window center Y")
    check(shrunkCenter.insideFrame, "Uniformly shrunk window center inside")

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
    let config = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: 1.8, style: .clicks)

    // 1. Single click -> 1 segment at 1.8x centered on click, ends after ~1.5s idle
    let singleClickLog = makeTestLog(
        duration: 8.0,
        events: [.mouseDown(t: 2.0, x: 960, y: 540, button: .left, clickCount: 1, inside: true)]
    )
    let singleSegments = ZoomPlanner.plan(log: singleClickLog, config: config)
    check(singleSegments.count == 1, "Single click should produce 1 segment, got \(singleSegments.count)")
    if let seg = singleSegments.first {
        // #43 predictive cut: the zoom-in move (0.35–0.8 s) finishes >= leadIn before the click.
        check(seg.startTime >= 2.0 - 0.8 - config.leadInSeconds - 1e-4 && seg.startTime <= 2.0 - 0.35 - config.leadInSeconds + 1e-4,
              "Single click startTime leads the click by one move + leadIn (got \(seg.startTime))")
        let singleCam = ZoomCameraTimeline(duration: 8.0, videoSize: CGSize(width: 1920, height: 1080), segments: singleSegments, cursorSamples: [])
        checkApprox(singleCam.cameraRect(at: 2.0 - config.leadInSeconds).zoomLevel, 1.8, tolerance: 1e-3, "Single click: zoom-in finished before the click")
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
        check(seg.startTime >= 1.5 - 0.8 - config.leadInSeconds - 1e-4 && seg.startTime <= 1.5 - 0.35 - config.leadInSeconds + 1e-4,
              "Cluster startTime anchored to first click minus one move + leadIn (got \(seg.startTime))")
        checkApprox(seg.endTime, 2.8 + config.idleZoomOutSeconds, tolerance: 1e-4, "Cluster endTime extends to second click + idle")
    }

    // 3. Distant clicks: far-and-soon pans within 1 session (0 pumps); far-and-later splits into 2 non-overlapping segments
    let distantSoonLog = makeTestLog(
        duration: 10.0,
        events: [
            .mouseDown(t: 1.0, x: 150, y: 150, button: .left, clickCount: 1, inside: true),
            .mouseDown(t: 2.6, x: 1750, y: 950, button: .left, clickCount: 1, inside: true),
        ]
    )
    let distantSoonSegments = ZoomPlanner.plan(log: distantSoonLog, config: config)
    check(distantSoonSegments.count == 1, "Far-and-soon clicks (1.6s apart) should pan in 1 session without pumping, got \(distantSoonSegments.count)")
    if let seg = distantSoonSegments.first {
        check(seg.focusKeyframes.count >= 2, "Far-and-soon session should contain focus keyframes to pan across points")
    }

    let distantLaterLog = makeTestLog(
        duration: 14.0,
        events: [
            .mouseDown(t: 1.0, x: 150, y: 150, button: .left, clickCount: 1, inside: true),
            .mouseDown(t: 9.0, x: 1750, y: 950, button: .left, clickCount: 1, inside: true),
        ]
    )
    let distantLaterSegments = ZoomPlanner.plan(log: distantLaterLog, config: config)
    check(distantLaterSegments.count == 2, "Far-and-later clicks (8s apart) should produce 2 segments, got \(distantLaterSegments.count)")
    if distantLaterSegments.count == 2 {
        check(distantLaterSegments[0].endTime <= distantLaterSegments[1].startTime + 1e-9, "Segments must be non-overlapping")
    }

    // 4. Edge clamping: top-left & bottom-right corner clicks stay strictly clamped to valid viewport centers
    let cornerLog = makeTestLog(
        duration: 14.0,
        events: [
            .mouseDown(t: 1.0, x: 8, y: 10, button: .left, clickCount: 1, inside: true),
            .mouseDown(t: 8.5, x: 1912, y: 1072, button: .left, clickCount: 1, inside: true),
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
        checkApprox(seg.endTime, 3.1 + max(config.idleZoomOutSeconds, ZoomPlanner.typingIdleZoomOutSeconds), tolerance: 1e-4, "Typing burst extends zoom until last key + typing hold (#45)")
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

// MARK: - #127 Smart zoom 3.0 phase 2: planner logic

/// Cursor parked at each listed position from its time on (60 Hz), starting at the first position.
private func parkedCursorSamples(_ stops: [(t: Double, x: Double, y: Double)], duration: Double) -> [RecordingEventLog.CursorSample] {
    guard let first = stops.first else { return [] }
    var samples: [RecordingEventLog.CursorSample] = []
    var current = first
    var idx = 0
    var t = 0.0
    while t <= duration {
        while idx < stops.count && stops[idx].t <= t {
            current = stops[idx]
            idx += 1
        }
        samples.append(.init(t: t, x: current.x, y: current.y, inside: true))
        t += 1.0 / 60.0
    }
    return samples
}

/// Shortest full-frame stretch between two zoomed stretches of the baked camera (nil when none).
private func shortestFullFrameGap(_ camera: ZoomCameraTimeline, duration: Double) -> Double? {
    var shortest: Double?
    var everZoomed = false
    var fullSince: Double?
    var t = 0.0
    while t <= duration {
        if camera.cameraRect(at: t).width < 0.999 {
            if everZoomed, let since = fullSince { shortest = min(shortest ?? .infinity, t - since) }
            everZoomed = true
            fullSince = nil
        } else if fullSince == nil {
            fullSince = t
        }
        t += 1.0 / 60.0
    }
    return shortest
}

private func rectContains(_ rect: CameraRect, x: Double, y: Double) -> Bool {
    x >= rect.x - 1e-6 && x <= rect.x + rect.width + 1e-6 && y >= rect.y - 1e-6 && y <= rect.y + rect.height + 1e-6
}

private func testPlannerLogicIssue127() {
    print("Running testPlannerLogicIssue127...")
    let size = CGSize(width: 1920, height: 1080)
    let follow = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: 1.8, style: .follow)
    let clicks = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: 1.8, style: .clicks)

    // 1. Follow: purposeful motion never opens a span; it may only extend one a click opened.
    func sweep(from start: Double, to end: Double, x0: Double, x1: Double, y: Double) -> [RecordingEventLog.CursorSample] {
        stride(from: start, through: end, by: 1.0 / 60.0).map { t in
            .init(t: t, x: x0 + (x1 - x0) * (t - start) / (end - start), y: y, inside: true)
        }
    }
    let motionOnly = makeTestLog(duration: 10.0, cursorSamples: sweep(from: 1.0, to: 4.0, x0: 300, x1: 1500, y: 500))
    check(ZoomPlanner.plan(log: motionOnly, config: follow).isEmpty, "#127 Follow: cursor motion alone must not open a zoom")

    let clickThenMotion = makeTestLog(
        duration: 10.0,
        cursorSamples: parkedCursorSamples([(0.0, 400, 500)], duration: 1.2) + sweep(from: 1.3, to: 3.5, x0: 400, x1: 700, y: 500)
            + parkedCursorSamples([(3.52, 700, 500)], duration: 10.0).filter { $0.t > 3.5 },
        events: [.mouseDown(t: 1.0, x: 400, y: 500, button: .left, clickCount: 1, inside: true)]
    )
    let extended = ZoomPlanner.plan(log: clickThenMotion, config: follow)
    check(extended.count == 1, "#127 Follow: a click opens one span (got \(extended.count))")
    if let seg = extended.last {
        check(seg.endTime >= 3.5, "#127 Follow: motion inside an active span extends it (end \(seg.endTime))")
        check(seg.endTime <= 3.5 + 1.5, "#127 Follow: zoom-out follows soon after motion stops (end \(seg.endTime))")
    }

    let motionAfterSpan = makeTestLog(
        duration: 12.0,
        cursorSamples: parkedCursorSamples([(0.0, 400, 500)], duration: 5.9) + sweep(from: 6.0, to: 9.0, x0: 400, x1: 1500, y: 500),
        events: [.mouseDown(t: 1.0, x: 400, y: 500, button: .left, clickCount: 1, inside: true)]
    )
    let afterSpan = ZoomPlanner.plan(log: motionAfterSpan, config: follow)
    check(afterSpan.count == 1 && (afterSpan.last?.endTime ?? 99) < 6.0,
          "#127 Follow: motion after the span zoomed out does not re-open it (segments \(afterSpan.map { ($0.startTime, $0.endTime) }))")

    // 2. Shorter hold after the last action in both styles; typing keeps its longer hold.
    let parkedClick = makeTestLog(
        duration: 10.0,
        cursorSamples: parkedCursorSamples([(0.0, 960, 540)], duration: 10.0),
        events: [.mouseDown(t: 2.0, x: 960, y: 540, button: .left, clickCount: 1, inside: true)]
    )
    for (name, cfg) in [("follow", follow), ("clicks", clicks)] {
        let segs = ZoomPlanner.plan(log: parkedClick, config: cfg)
        let hold = (segs.last?.endTime ?? 0) - 2.0
        check(segs.count == 1 && hold >= 0.9 && hold <= 1.3, "#127 \(name): hold after a lone click is ~1.2 s, was 1.8–2.0 s (got \(hold))")
    }
    check(clicks.idleZoomOutSeconds < 1.8 && clicks.sessionGapSeconds < 3.0, "#127 Clicks medium hold and bridge gap come down")
    check(ZoomPlanner.typingIdleZoomOutSeconds > clicks.idleZoomOutSeconds, "#127 Typing keeps its longer hold")

    // 3. No pumping: never a zoom-out/zoom-in pair with under ~1 s of full frame, for any gap between two clicks.
    var pumpFailures: [String] = []
    for (name, cfg) in [("follow", follow), ("clicks", clicks)] {
        for far in [false, true] {
            for step in 0...50 {
                let gap = 1.0 + Double(step) * 0.1
                let x2 = far ? 1700.0 : 1000.0
                let y2 = far ? 900.0 : 560.0
                let log = makeTestLog(
                    duration: 14.0,
                    cursorSamples: parkedCursorSamples([(0.0, 400, 300), (1.0 + gap - 0.6, x2, y2)], duration: 14.0),
                    events: [
                        .mouseDown(t: 1.0, x: 400, y: 300, button: .left, clickCount: 1, inside: true),
                        .mouseDown(t: 1.0 + gap, x: x2, y: y2, button: .left, clickCount: 1, inside: true),
                    ]
                )
                let camera = ZoomCameraTimeline(duration: 14.0, videoSize: size, segments: ZoomPlanner.plan(log: log, config: cfg), cursorSamples: [])
                if let shortest = shortestFullFrameGap(camera, duration: 14.0), shortest < 0.95 {
                    pumpFailures.append("\(name) far=\(far) gap=\(gap): \(shortest)")
                }
            }
        }
    }
    check(pumpFailures.isEmpty, "#127 No zoom-out/zoom-in pair with < 1 s full frame: \(pumpFailures.prefix(5))")

    // 4. Double-click gets one palette step tighter than a single click, capped at the user's zoom.
    //    Two opposite-corner clicks 1.8 s apart step both shots out to the wide level; a double-click
    //    on the second one tightens its shot back to the user's level.
    func cornerJump(clickCount: Int, style: ZoomStyle) -> CameraRect {
        let log = makeTestLog(
            duration: 10.0,
            events: [
                .mouseDown(t: 1.0, x: 150, y: 150, button: .left, clickCount: 1, inside: true),
                .mouseDown(t: 2.8, x: 1750, y: 950, button: .left, clickCount: clickCount, inside: true),
            ]
        )
        let cfg = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: 1.8, style: style)
        return ZoomCameraTimeline(duration: 10.0, videoSize: size, segments: ZoomPlanner.plan(log: log, config: cfg), cursorSamples: [])
            .cameraRect(at: 2.8)
    }
    for style in [ZoomStyle.clicks, .follow] {
        let single = cornerJump(clickCount: 1, style: style)
        let double = cornerJump(clickCount: 2, style: style)
        check(double.zoomLevel >= single.zoomLevel + 0.29, "#127 \(style.rawValue): double-click shot is tighter (single \(single.zoomLevel), double \(double.zoomLevel))")
        check(double.zoomLevel <= 1.8 + 1e-3, "#127 \(style.rawValue): double-click capped at user zoom (got \(double.zoomLevel))")
        check(rectContains(double, x: 1750.0 / 1920.0, y: 950.0 / 1080.0), "#127 \(style.rawValue): double-click stays in frame")
    }
    let loneDouble = makeTestLog(duration: 8.0, events: [.mouseDown(t: 2.0, x: 960, y: 540, button: .left, clickCount: 2, inside: true)])
    checkApprox(ZoomPlanner.plan(log: loneDouble, config: clicks).first?.zoomLevel ?? 0, 1.8, tolerance: 1e-4, "#127 Lone double-click at user zoom stays capped at 1.8x")

    // 5. Right-click frames the context-menu area down-right of the cursor.
    for (name, cfg) in [("follow", follow), ("clicks", clicks)] {
        func shot(_ button: RecordingEventLog.MouseButton) -> CameraRect {
            let log = makeTestLog(
                duration: 8.0,
                cursorSamples: parkedCursorSamples([(0.0, 700, 400)], duration: 8.0),
                events: [
                    .mouseDown(t: 2.0, x: 700, y: 400, button: button, clickCount: 1, inside: true),
                    .mouseUp(t: 2.1, x: 700, y: 400, button: button, inside: true),
                ]
            )
            return ZoomCameraTimeline(duration: 8.0, videoSize: size, segments: ZoomPlanner.plan(log: log, config: cfg), cursorSamples: [])
                .cameraRect(at: 2.3)
        }
        let left = shot(.left)
        let right = shot(.right)
        let cx = 700.0 / 1920.0, cy = 400.0 / 1080.0
        check(right.zoomLevel > 1.0 && rectContains(right, x: cx, y: cy), "#127 \(name): right-click stays in frame")
        check(right.x + right.width / 2 > left.x + left.width / 2 + 0.02 && right.y + right.height / 2 > left.y + left.height / 2 + 0.05,
              "#127 \(name): right-click shot sits down-right of the left-click shot (left \(left), right \(right))")
        check(rectContains(right, x: cx + 0.10, y: cy + 0.20), "#127 \(name): right-click shot shows the menu area")
    }

    // 6. Clicks only: the pointer is parked far away while the user types into the clicked field.
    //    Typing focus wins: the camera keeps the field instead of re-framing on the parked pointer.
    let walkAway = makeTestLog(
        duration: 12.0,
        cursorSamples: parkedCursorSamples([(0.0, 400, 300), (1.4, 1700, 900)], duration: 12.0),
        events: [.mouseDown(t: 1.0, x: 400, y: 300, button: .left, clickCount: 1, inside: true)]
            + stride(from: 1.5, through: 4.0, by: 0.25).map { RecordingEventLog.InputEvent.keyDown(t: $0) }
    )
    let walkSegs = ZoomPlanner.plan(log: walkAway, config: clicks)
    let walkCamera = ZoomCameraTimeline(duration: 12.0, videoSize: size, segments: walkSegs, cursorSamples: [])
    check(rectContains(walkCamera.cameraRect(at: 1.0), x: 400.0 / 1920.0, y: 300.0 / 1080.0), "#127 Clicks: click in frame when it happens")
    var fieldOutTicks = 0
    for t in stride(from: 1.5, through: 4.0, by: 1.0 / 60.0) {
        let rect = walkCamera.cameraRect(at: t)
        if rect.width > 0.999 || !rectContains(rect, x: 400.0 / 1920.0, y: 300.0 / 1080.0) { fieldOutTicks += 1 }
    }
    check(fieldOutTicks == 0, "#127 Clicks: typed-into field stays zoomed and in frame while typing (\(fieldOutTicks) ticks out)")

    //    After the last action, the camera zooms out once the cursor has left the held shot for 0.25 s,
    //    never sooner than ~0.9 s after that action (the smoothed cursor leaves a little before 2.0).
    for (leaveAt, expectedEnd) in [(1.3, 1.9), (2.0, 2.2)] {
        let leaveAfterClick = makeTestLog(
            duration: 10.0,
            cursorSamples: parkedCursorSamples([(0.0, 400, 300), (leaveAt, 1700, 900)], duration: 10.0),
            events: [.mouseDown(t: 1.0, x: 400, y: 300, button: .left, clickCount: 1, inside: true)]
        )
        if let seg = ZoomPlanner.plan(log: leaveAfterClick, config: clicks).first {
            checkApprox(seg.endTime, expectedEnd, tolerance: 0.02, "#127 Clicks: cursor leaving at \(leaveAt) s zooms out at \(expectedEnd) s")
        } else {
            check(false, "#127 Clicks: click with cursor leaving still zooms")
        }
    }

    // 7. Opening click right after a fast flick: the frame is fit on the click, not on where the cursor
    //    was before the flick (review of #135).
    let flickSamples: [RecordingEventLog.CursorSample] = stride(from: 0.0, through: 8.0, by: 1.0 / 60.0).map { t in
        let u = min(max((t - 1.65) / 0.3, 0.0), 1.0)
        let eased = u * u * (3.0 - 2.0 * u)
        return .init(t: t, x: 300 + 1200 * eased, y: 900 - 600 * eased, inside: true)
    }
    let flickLog = makeTestLog(
        duration: 8.0,
        cursorSamples: flickSamples,
        events: [
            .mouseDown(t: 2.0, x: 1500, y: 300, button: .left, clickCount: 1, inside: true),
            .mouseUp(t: 2.08, x: 1500, y: 300, button: .left, inside: true),
        ]
    )
    for (name, cfg) in [("follow", follow), ("clicks", clicks)] {
        let camera = ZoomCameraTimeline(duration: 8.0, videoSize: size, segments: ZoomPlanner.plan(log: flickLog, config: cfg), cursorSamples: [])
        let rect = camera.cameraRect(at: 2.0)
        check(rect.zoomLevel >= 1.2 && rectContains(rect, x: 1500.0 / 1920.0, y: 300.0 / 1080.0),
              "#127 \(name): click after a 0.3 s flick is zoomed and in frame (rect \(rect))")
    }

    // 8. Follow: motion already going on when the opening click lands keeps the span open.
    let motionSamples: [RecordingEventLog.CursorSample] = stride(from: 0.0, through: 10.0, by: 1.0 / 60.0).map { t in
        .init(t: t, x: 400 + 600 * min(max((t - 1.8) / 4.2, 0.0), 1.0), y: 500, inside: true)
    }
    let clickInMotion = makeTestLog(
        duration: 10.0,
        cursorSamples: motionSamples,
        events: [.mouseDown(t: 2.0, x: 400 + 600 * (0.2 / 4.2), y: 500, button: .left, clickCount: 1, inside: true)]
    )
    let inMotionSegs = ZoomPlanner.plan(log: clickInMotion, config: follow)
    check(inMotionSegs.count == 1 && (inMotionSegs.last?.endTime ?? 0) >= 6.0,
          "#127 Follow: motion that began before the opening click extends the span (segments \(inMotionSegs.map { ($0.startTime, $0.endTime) }))")

    // 9. Clicks: a cursor that grazes out of the held shot for a moment does not end the zoom early.
    let grazeLog = makeTestLog(
        duration: 8.0,
        cursorSamples: parkedCursorSamples([(0.0, 960, 540), (2.1, 1850, 1000), (2.4, 960, 540)], duration: 8.0),
        events: [.mouseDown(t: 2.0, x: 960, y: 540, button: .left, clickCount: 1, inside: true)]
    )
    let grazeSegs = ZoomPlanner.plan(log: grazeLog, config: clicks)
    check(grazeSegs.count == 1 && (grazeSegs.first?.endTime ?? 0) >= 2.9,
          "#127 Clicks: brief graze out of frame keeps the zoom (segments \(grazeSegs.map { ($0.startTime, $0.endTime) }))")

    // 10. Clicks: pointer already waits at the next click, so the camera moves there after ~1 s instead
    //     of holding an empty frame until the next cut.
    for gap in [3.1, 3.3, 3.5] {
        let waitLog = makeTestLog(
            duration: 10.0,
            cursorSamples: parkedCursorSamples([(0.0, 400, 300), (1.6, 1700, 900)], duration: 10.0),
            events: [
                .mouseDown(t: 1.0, x: 400, y: 300, button: .left, clickCount: 1, inside: true),
                .mouseDown(t: 1.0 + gap, x: 1700, y: 900, button: .left, clickCount: 1, inside: true),
            ]
        )
        let camera = ZoomCameraTimeline(duration: 10.0, videoSize: size, segments: ZoomPlanner.plan(log: waitLog, config: clicks), cursorSamples: [])
        var outTicks = 0
        for t in stride(from: 1.6, through: 10.0, by: 1.0 / 60.0) {
            let rect = camera.cameraRect(at: t)
            if rect.width < 0.999 && !rectContains(rect, x: 1700.0 / 1920.0, y: 900.0 / 1080.0) { outTicks += 1 }
        }
        check(Double(outTicks) <= 1.6 * 60.0, "#127 Clicks gap \(gap): zoomed frame without the waiting pointer \(outTicks) ticks")
        let rect = camera.cameraRect(at: 1.0 + gap)
        check(rect.zoomLevel >= 1.2 && rectContains(rect, x: 1700.0 / 1920.0, y: 900.0 / 1080.0), "#127 Clicks gap \(gap): next click zoomed and in frame")
    }

    // 11. Real double-click (press with clickCount 1, then 2) shortly after another click: the
    //     tighter double-click shot is skipped when it can't settle, so the camera does not move
    //     between the two presses.
    for (x, y) in [(1100.0, 700.0), (1750.0, 950.0)] {
        let dblAfterClick = makeTestLog(
            duration: 8.0,
            events: [
                .mouseDown(t: 1.0, x: 150, y: 150, button: .left, clickCount: 1, inside: true),
                .mouseDown(t: 2.0, x: x, y: y, button: .left, clickCount: 1, inside: true),
                .mouseDown(t: 2.2, x: x, y: y, button: .left, clickCount: 2, inside: true),
            ]
        )
        for (name, cfg) in [("follow", follow), ("clicks", clicks)] {
            let camera = ZoomCameraTimeline(duration: 8.0, videoSize: size, segments: ZoomPlanner.plan(log: dblAfterClick, config: cfg), cursorSamples: [])
            let first = camera.cameraRect(at: 2.0)
            let second = camera.cameraRect(at: 2.2)
            let still = abs(first.width - second.width) < 0.002
            check(still && rectContains(second, x: x / 1920.0, y: y / 1080.0),
                  "#127 \(name): no zoom change between the presses of a double-click at (\(x), \(y)) 1 s after a click (\(first) → \(second))")
        }
    }

    // 12. Clicks: one stray cursor sample after typing does not end the hold.
    let strayLog = makeTestLog(
        duration: 12.0,
        cursorSamples: parkedCursorSamples([(0.0, 960, 540), (6.5, 1850, 1000), (6.6, 960, 540)], duration: 12.0),
        events: [.mouseDown(t: 1.0, x: 960, y: 540, button: .left, clickCount: 1, inside: true)]
            + stride(from: 1.2, through: 5.0, by: 0.2).map { RecordingEventLog.InputEvent.keyDown(t: $0) }
    )
    let straySegs = ZoomPlanner.plan(log: strayLog, config: clicks)
    check(straySegs.count == 1 && (straySegs.first?.endTime ?? 0) >= 8.0,
          "#127 Clicks: 0.1 s graze after typing keeps the typing hold (segments \(straySegs.map { ($0.startTime, $0.endTime) }))")

    // 13. Follow: motion already going on when a bridging click lands keeps the span open to its end.
    let bridgeMotion = makeTestLog(
        duration: 10.0,
        cursorSamples: stride(from: 0.0, through: 10.0, by: 1.0 / 60.0).map { t in
            .init(t: t, x: 400 + 900 * min(max((t - 2.6) / 1.8, 0.0), 1.0), y: 500, inside: true)
        },
        events: [
            .mouseDown(t: 1.0, x: 400, y: 500, button: .left, clickCount: 1, inside: true),
            .mouseDown(t: 2.9, x: 400 + 900 * (0.3 / 1.8), y: 500, button: .left, clickCount: 1, inside: true),
        ]
    )
    let bridgeSegs = ZoomPlanner.plan(log: bridgeMotion, config: follow)
    check(bridgeSegs.count == 1 && (bridgeSegs.last?.endTime ?? 0) >= 4.4 + 0.8 - 0.05,
          "#127 Follow: motion overlapping a bridging click extends the span (segments \(bridgeSegs.map { ($0.startTime, $0.endTime) }))")

    // 14. Follow: a far second click <= 1 s after the opening click is framed (one wider shot or
    //     both at the wide level), like Clicks only's short-gap rule.
    for zoomLevel in [1.8, 2.5] {
        let cfg = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: zoomLevel, style: .follow)
        var offFrame = 0
        let pairs: [(Double, Double, Double, Double, Double)] = [
            (300, 250, 1500, 800, 0.5), (1600, 200, 400, 850, 0.8), (250, 900, 1450, 300, 1.0),
            (1700, 900, 600, 200, 0.4), (900, 150, 1000, 950, 0.7), (200, 540, 1700, 540, 0.9),
        ]
        for (x1, y1, x2, y2, gap) in pairs {
            let t1 = 2.0, t2 = 2.0 + gap
            let log = makeTestLog(
                duration: 9.0,
                cursorSamples: stride(from: 0.0, through: 9.0, by: 1.0 / 60.0).map { t in
                    let u = min(max((t - (t2 - 0.25)) / 0.2, 0.0), 1.0)
                    return .init(t: t, x: x1 + (x2 - x1) * u, y: y1 + (y2 - y1) * u, inside: true)
                },
                events: [
                    .mouseDown(t: t1, x: x1, y: y1, button: .left, clickCount: 1, inside: true),
                    .mouseDown(t: t2, x: x2, y: y2, button: .left, clickCount: 1, inside: true),
                ]
            )
            let camera = ZoomCameraTimeline(duration: 9.0, videoSize: size, segments: ZoomPlanner.plan(log: log, config: cfg), cursorSamples: [])
            for (t, x, y) in [(t1, x1, y1), (t2, x2, y2)] {
                let rect = camera.cameraRect(at: t)
                if rect.width < 0.999 && !rectContains(rect, x: x / 1920.0, y: y / 1080.0) { offFrame += 1 }
            }
        }
        // main and the planner before this rule: 5 of these 6 second clicks off frame.
        check(offFrame <= 2, "#127 Follow \(zoomLevel)x: far second click right after the opening click stays in frame (\(offFrame)/\(pairs.count * 2) off)")
    }

    // 15. Press-and-hold: the hold after a click counts from the release.
    let pressHold = makeTestLog(
        duration: 10.0,
        cursorSamples: parkedCursorSamples([(0.0, 600, 400)], duration: 10.0),
        events: [
            .mouseDown(t: 1.0, x: 600, y: 400, button: .left, clickCount: 1, inside: true),
            .mouseUp(t: 3.0, x: 600, y: 400, button: .left, inside: true),
        ]
    )
    for (name, cfg) in [("follow", follow), ("clicks", clicks)] {
        let end = ZoomPlanner.plan(log: pressHold, config: cfg).last?.endTime ?? 0
        check(end >= 3.0 + 1.0, "#127 \(name): press held 2 s stays zoomed after the release (ends \(end))")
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

    // #43: auto segments are still shots. The planner, not the camera, decides cuts, so a cursor
    // move inside one auto segment without keyframes never pans the baked camera.
    let heldCenterAt4_2 = deadZoneCamera.cameraRect(at: 4.2).center
    checkApprox(heldCenterAt4_2.x, 0.5, tolerance: 1e-4, "Auto shot holds still when the cursor moves (no dead-zone chase)")

    // 3. Random-access determinism (F8c scrubbing)
    let rA = deadZoneCamera.cameraRect(at: 2.345)
    _ = deadZoneCamera.cameraRect(at: 4.9)
    _ = deadZoneCamera.cameraRect(at: 0.1)
    let rB = deadZoneCamera.cameraRect(at: 2.345)
    check(rA == rB, "Random-access camera evaluation must be order-independent")

    // 4. Adjacent segments pan smoothly without zooming out
    let adjA = ZoomSegment(
        startTime: 1.0,
        endTime: 3.0,
        zoomLevel: 1.8,
        focus: ZoomFocusPoint(x: 0.30, y: 0.35),
        source: .click
    )
    let adjB = ZoomSegment(
        startTime: 3.0,
        endTime: 5.0,
        zoomLevel: 1.8,
        focus: ZoomFocusPoint(x: 0.70, y: 0.65),
        source: .click
    )
    let adjCamera = ZoomCameraTimeline(
        duration: 6.5,
        videoSize: CGSize(width: 1920, height: 1080),
        segments: [adjA, adjB],
        cursorSamples: []
    )
    var minZoomAcrossSeam = Double.infinity
    for step in 0...120 {
        let t = 2.0 + Double(step) / 60.0 // [2.0, 4.0] spanning the seam at 3.0
        minZoomAcrossSeam = min(minZoomAcrossSeam, adjCamera.cameraRect(at: t).zoomLevel)
    }
    check(minZoomAcrossSeam > 1.72, "Adjacent segments must pan without zooming out (min zoom across seam=\(minZoomAcrossSeam))")
    check(adjCamera.cameraRect(at: 2.5).center.x < 0.36, "Adjacent segment A settled near left focus")
    check(adjCamera.cameraRect(at: 4.2).center.x > 0.64, "Adjacent segment B panned smoothly to right focus")
}

// MARK: - Smart Zoom 2.0 Evaluation & Invariants

private struct PlannerEvalScenario {
    let id: String
    let name: String
    let log: RecordingEventLog
    let activeWindows: [(start: Double, end: Double)]
}

private struct PlannerEvalMetrics {
    let segmentCount: Int
    let zoomIns: Int
    let pumps: Int
    let activeTimeZoomedPercent: Double
    let longestIdleWhileZoomedSeconds: Double
}

private func buildSmoothCursorPath(
    duration: Double,
    keyframes: [(t: Double, x: Double, y: Double)],
    jitterAmplitudePx: Double = 0.0
) -> [RecordingEventLog.CursorSample] {
    let steps = Int((duration * 60.0).rounded())
    var samples: [RecordingEventLog.CursorSample] = []
    samples.reserveCapacity(steps + 1)
    var kfIdx = 0
    for step in 0...steps {
        let t = min(Double(step) / 60.0, duration)
        while kfIdx + 1 < keyframes.count && keyframes[kfIdx + 1].t <= t {
            kfIdx += 1
        }
        let x: Double
        let y: Double
        if kfIdx + 1 < keyframes.count {
            let a = keyframes[kfIdx]
            let b = keyframes[kfIdx + 1]
            let span = b.t - a.t
            let u = span > 1e-6 ? min(max((t - a.t) / span, 0.0), 1.0) : 0.0
            let eased = u * u * (3.0 - 2.0 * u)
            x = a.x + (b.x - a.x) * eased
            y = a.y + (b.y - a.y) * eased
        } else {
            x = keyframes[kfIdx].x
            y = keyframes[kfIdx].y
        }
        let jx = jitterAmplitudePx > 0 ? sin(Double(step) * 0.7) * jitterAmplitudePx : 0.0
        let jy = jitterAmplitudePx > 0 ? cos(Double(step) * 0.5) * jitterAmplitudePx : 0.0
        samples.append(.init(t: t, x: x + jx, y: y + jy, inside: true))
    }
    return samples
}

private func evaluatePlannerScenario(
    _ scenario: PlannerEvalScenario,
    config: ZoomPlannerConfig = .forSensitivity(.medium, zoomLevel: ZoomPlannerConfig.defaultZoomLevel, style: .clicks)
) -> (segments: [ZoomSegment], camera: ZoomCameraTimeline, metrics: PlannerEvalMetrics) {
    let segments = ZoomPlanner.plan(log: scenario.log, config: config)
    let duration = scenario.log.video.duration
    let size = CGSize(width: scenario.log.video.width, height: scenario.log.video.height)
    let camera = ZoomCameraTimeline(
        duration: duration,
        videoSize: size,
        segments: segments,
        cursorSamples: scenario.log.cursorSamples
    )

    var spans: [(start: Double, end: Double, startFocus: ZoomFocusPoint, endFocus: ZoomFocusPoint)] = []
    for seg in segments {
        let segStartFocus = seg.focus(at: seg.startTime)
        let segEndFocus = seg.focus(at: seg.endTime)
        if var last = spans.last, seg.startTime - last.end <= 0.02 {
            last.end = max(last.end, seg.endTime)
            last.endFocus = segEndFocus
            spans[spans.count - 1] = last
        } else {
            spans.append((seg.startTime, seg.endTime, segStartFocus, segEndFocus))
        }
    }

    let zoomIns = spans.count
    var pumps = 0
    if spans.count > 1 {
        let viewportRadius = 0.5 / max(1.0, config.zoomLevel)
        // #127: a pump is a zoom-out and zoom-in with under ~1 s of full frame between them (the
        // zoom-out move takes up to `maxTransitionDuration` of the gap), in the same area or not.
        let sameAreaPumpThreshold = 1.0 + ZoomCameraTimeline.maxTransitionDuration - 1e-6
        let farJumpPumpThreshold = sameAreaPumpThreshold
        for i in 1..<spans.count {
            let gap = spans[i].start - spans[i - 1].end
            let sameArea = spans[i - 1].endFocus.distance(to: spans[i].startFocus) <= viewportRadius
            if sameArea {
                if gap < sameAreaPumpThreshold {
                    pumps += 1
                }
            } else if gap < farJumpPumpThreshold {
                pumps += 1
            }
        }
    }

    let rate = 60.0
    let dt = 1.0 / rate
    let steps = Int(ceil(duration * rate))

    var activeTicks = 0
    var activeZoomedTicks = 0
    var currentIdleZoomStreak = 0
    var maxIdleZoomStreak = 0

    for step in 0...steps {
        let t = min(Double(step) * dt, duration)
        let zoomed = camera.cameraRect(at: t).zoomLevel >= 1.15
        let active = scenario.activeWindows.contains { t >= $0.start && t <= $0.end }
        if active {
            activeTicks += 1
            if zoomed { activeZoomedTicks += 1 }
            currentIdleZoomStreak = 0
        } else if zoomed {
            currentIdleZoomStreak += 1
            maxIdleZoomStreak = max(maxIdleZoomStreak, currentIdleZoomStreak)
        } else {
            currentIdleZoomStreak = 0
        }
    }

    let activePct = activeTicks > 0 ? (Double(activeZoomedTicks) / Double(activeTicks)) * 100.0 : 0.0
    let longestIdle = Double(maxIdleZoomStreak) * dt
    let metrics = PlannerEvalMetrics(
        segmentCount: segments.count,
        zoomIns: zoomIns,
        pumps: pumps,
        activeTimeZoomedPercent: activePct,
        longestIdleWhileZoomedSeconds: longestIdle
    )
    return (segments, camera, metrics)
}

private func verifyPlannerAndCameraInvariants(
    label: String,
    log: RecordingEventLog,
    config: ZoomPlannerConfig = .forSensitivity(.medium, zoomLevel: ZoomPlannerConfig.defaultZoomLevel, style: .clicks)
) {
    let segments = ZoomPlanner.plan(log: log, config: config)
    let segmentsAgain = ZoomPlanner.plan(log: log, config: config)
    var failure: String?

    if segments != segmentsAgain {
        failure = "planner must be deterministic with stable IDs"
    }

    let duration = max(0.0, log.video.duration)
    let lowerZoom = min(max(1.0, config.minAdaptiveZoomLevel), config.zoomLevel)
    if failure == nil {
        for (idx, seg) in segments.enumerated() {
            if !(seg.startTime.isFinite && seg.endTime.isFinite && seg.zoomLevel.isFinite
                 && seg.focus.x.isFinite && seg.focus.y.isFinite) {
                failure = "segment \(idx) has non-finite values"
                break
            }
            if seg.startTime < -1e-9 || seg.endTime > duration + 1e-9 {
                failure = "segment \(idx) [\(seg.startTime)..\(seg.endTime)] outside [0, \(duration)]"
                break
            }
            if (seg.endTime - seg.startTime) < config.minSegmentDurationSeconds - 1e-9 {
                failure = "segment \(idx) shorter than minSegmentDurationSeconds"
                break
            }
            if seg.zoomLevel < lowerZoom - 1e-9 || seg.zoomLevel > config.zoomLevel + 1e-9 {
                failure = "segment \(idx) zoom \(seg.zoomLevel) outside [\(lowerZoom), \(config.zoomLevel)]"
                break
            }
            if idx > 0 && segments[idx - 1].endTime > seg.startTime + 1e-9 {
                failure = "segments \(idx - 1) and \(idx) overlap"
                break
            }
            var prevKfTime = seg.startTime - 1e-9
            for kf in seg.focusKeyframes {
                if !(kf.time.isFinite && kf.focus.x.isFinite && kf.focus.y.isFinite) {
                    failure = "segment \(idx) has non-finite keyframe"
                    break
                }
                if kf.time < prevKfTime - 1e-9 || kf.time > seg.endTime + 1e-9 {
                    failure = "segment \(idx) keyframe at \(kf.time) out of order or outside bounds"
                    break
                }
                if let factor = kf.zoomFactor, !(factor.isFinite && factor > 0 && factor <= 1.0 + 1e-9) {
                    failure = "segment \(idx) keyframe zoomFactor \(factor) out of (0, 1]"
                    break
                }
                prevKfTime = kf.time
            }
            if failure != nil { break }
        }
    }

    if failure == nil {
        let camera = ZoomCameraTimeline(
            duration: duration,
            videoSize: CGSize(width: log.video.width, height: log.video.height),
            segments: segments,
            cursorSamples: log.cursorSamples
        )
        let checkSteps = max(1, Int(ceil(duration * 30.0)))
        for step in 0...checkSteps {
            let t = min(Double(step) / 30.0, duration)
            let rect = camera.cameraRect(at: t)
            if !(rect.x.isFinite && rect.y.isFinite && rect.width.isFinite && rect.height.isFinite) {
                failure = "non-finite camera rect at t=\(t)"
                break
            }
            if rect.x < -1e-9 || rect.y < -1e-9
                || rect.x + rect.width > 1.0 + 1e-9
                || rect.y + rect.height > 1.0 + 1e-9 {
                failure = "camera rect \(rect) out of [0, 1] at t=\(t)"
                break
            }
        }
    }

    check(failure == nil, "\(label): planner & camera invariants failed (\(failure ?? ""))")
}

private func recordingFixturesDirectory() -> URL {
    URL(filePath: #filePath)
        .deletingLastPathComponent()
        .appending(path: "fixtures/recording", directoryHint: .isDirectory)
}

private func sampleFraction(
    from start: Double,
    to end: Double,
    step: Double = 0.1,
    predicate: (Double) -> Bool
) -> Double {
    var total = 0
    var matched = 0
    var t = start
    while t <= end + 1e-6 {
        total += 1
        if predicate(t) { matched += 1 }
        t += step
    }
    return total > 0 ? Double(matched) / Double(total) : 0.0
}

private func sampleMean(
    from start: Double,
    to end: Double,
    step: Double = 0.1,
    value: (Double) -> Double
) -> Double {
    var total = 0
    var sum = 0.0
    var t = start
    while t <= end + 1e-6 {
        total += 1
        sum += value(t)
        t += step
    }
    return total > 0 ? sum / Double(total) : 0.0
}

private func testSmartZoom2EvaluationAndInvariants() throws {
    print("Running testSmartZoom2EvaluationAndInvariants...")

    // MARK: Real Recording Fixtures

    let fixturesDir = recordingFixturesDirectory()

    // Real fixture 1: panel-hover-clicks-29s (2940x1912, nav hover + clicks + idle gaps)
    do {
        let data = try Data(contentsOf: fixturesDir.appending(path: "panel-hover-clicks-29s.events.json"))
        let log = try RecordingEventLog.decodeJSON(data)
        let scen = PlannerEvalScenario(
            id: "real-panel-29s",
            name: "Real panel-hover-clicks-29s",
            log: log,
            activeWindows: [(3.70, 9.11), (9.64, 12.60), (18.46, 19.00), (23.27, 26.20)]
        )
        let res = evaluatePlannerScenario(scen)
        let m = res.metrics
        print("  Eval \(scen.id): segs=\(m.segmentCount), zoomIns=\(m.zoomIns), pumps=\(m.pumps), activeZoomed=\(String(format: "%.1f%%", m.activeTimeZoomedPercent)), longestIdle=\(String(format: "%.2fs", m.longestIdleWhileZoomedSeconds))")
        verifyPlannerAndCameraInvariants(label: "Real panel-29s", log: log)

        check(m.pumps == 0, "panel-hover-clicks-29s must have 0 pumps (got \(m.pumps))")

        // Zoom > 1.5 across the 4–9 s nav hover window (range-based fraction & mean)
        let hoverZoomedFraction = sampleFraction(from: 4.0, to: 9.0, step: 0.1) {
            res.camera.cameraRect(at: $0).zoomLevel > 1.5
        }
        let meanHoverZoom = sampleMean(from: 4.0, to: 9.0, step: 0.1) {
            res.camera.cameraRect(at: $0).zoomLevel
        }
        check(hoverZoomedFraction >= 0.95 && meanHoverZoom > 1.65,
              "panel-hover-clicks-29s must stay zoomed > 1.5x during 4–9 s nav hovers (frac=\(Int(hoverZoomedFraction * 100))%, mean=\(meanHoverZoom))")

        // Hover tracking strictly inside 4–9 s (excludes the 9.5 s click!)
        let firstSeg = res.segments.first
        let navKeyframes = (firstSeg?.focusKeyframes ?? []).filter { $0.time >= 3.5 && $0.time <= 9.0 }
        // #43 reverses hover tracking: the hovered nav items fit one shot, so the camera holds it.
        check(navKeyframes.count <= 1, "panel-hover-clicks-29s 4–9 s nav hovers stay in one still shot (keyframes=\(navKeyframes.count))")
        let navRect = res.camera.cameraRect(at: 6.5)
        let navStill = sampleFraction(from: 4.2, to: 9.0, step: 0.1) {
            let r = res.camera.cameraRect(at: $0)
            return abs(r.center.x - navRect.center.x) < 1e-3 && abs(r.center.y - navRect.center.y) < 1e-3
        }
        check(navStill >= 0.999, "panel-hover-clicks-29s camera holds still across 4–9 s nav hovers (frac=\(navStill))")

        // At higher zoom (2.2x) where top-edge clamping is tighter, camera y-centre increases inside 4–9 s alone
        let highZoomConfig = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: 2.2, style: .clicks)
        let highZoomCam = ZoomCameraTimeline(
            duration: log.video.duration,
            videoSize: CGSize(width: log.video.width, height: log.video.height),
            segments: ZoomPlanner.plan(log: log, config: highZoomConfig),
            cursorSamples: log.cursorSamples
        )
        let earlyCamY22 = sampleMean(from: 4.2, to: 5.5, step: 0.1) { highZoomCam.cameraRect(at: $0).center.y }
        let lateCamY22 = sampleMean(from: 8.3, to: 9.0, step: 0.1) { highZoomCam.cameraRect(at: $0).center.y }
        check(lateCamY22 >= earlyCamY22 - 1e-6,
              "panel-hover-clicks-29s camera never moves up against the 4–9 s nav hovers at 2.2x (early=\(earlyCamY22), late=\(lateCamY22))")

        // Range-based idle zoom-out checks (no false dwells holding zoom in 14.6–18.0 s or 28.0–29.1 s)
        let midIdleUnzoomedFraction = sampleFraction(from: 14.6, to: 18.0, step: 0.1) {
            res.camera.cameraRect(at: $0).zoomLevel < 1.05
        }
        check(midIdleUnzoomedFraction >= 0.85,
              "panel-hover-clicks-29s must stay < 1.05x for most of 14.6–18 s (got \(Int(midIdleUnzoomedFraction * 100))%)")

        let tailIdleUnzoomedFraction = sampleFraction(from: 28.0, to: log.video.duration, step: 0.1) {
            res.camera.cameraRect(at: $0).zoomLevel < 1.05
        }
        check(tailIdleUnzoomedFraction >= 0.85,
              "panel-hover-clicks-29s must stay < 1.05x for most of 28.0–end idle tail (got \(Int(tailIdleUnzoomedFraction * 100))%)")

        // <= 1 dwell outside 0–9.5 s
        let dwellSegmentsAfter95 = res.segments.filter { $0.source == .dwell && $0.startTime > 9.5 }
        check(dwellSegmentsAfter95.count <= 1,
              "panel-hover-clicks-29s must have <= 1 dwell segment outside 0–9.5 s (got \(dwellSegmentsAfter95.count))")

        // Fixture variant (in-memory, no new file): remove the dwell around 6.50 s by keeping
        // the cursor moving continuously across 6.15–7.80 s on the same panel. Previously this
        // ended session 0 at ~6.68 s and zoomed back in at ~9.52 s (2.84 s same-area pump).
        let movingCursorSamples: [RecordingEventLog.CursorSample] = log.cursorSamples.map { sample in
            guard sample.t >= 6.15 && sample.t <= 7.80 else { return sample }
            let u = (sample.t - 6.15) / (7.80 - 6.15)
            let x = 2540.0 + sin(u * 4.0 * .pi) * 55.0
            let y = 308.0 + u * 140.0
            return RecordingEventLog.CursorSample(t: sample.t, x: x, y: y, inside: true)
        }
        let noMidDwellLog = RecordingEventLog(
            schemaVersion: log.schemaVersion,
            createdAt: log.createdAt,
            videoFileName: log.videoFileName,
            source: log.source,
            video: log.video,
            audio: log.audio,
            keyTimingEnabled: log.keyTimingEnabled,
            cursorSamples: movingCursorSamples,
            events: log.events,
            geometryUpdates: log.geometryUpdates
        )
        let noMidDwellScen = PlannerEvalScenario(
            id: "real-panel-29s-no-650-dwell",
            name: "Real panel-hover-clicks-29s (6.50s dwell removed)",
            log: noMidDwellLog,
            activeWindows: scen.activeWindows
        )
        let noMidDwellRes = evaluatePlannerScenario(noMidDwellScen)
        verifyPlannerAndCameraInvariants(label: "Real panel-29s no-650-dwell", log: noMidDwellLog)
        check(noMidDwellRes.metrics.pumps == 0,
              "panel-hover-clicks-29s with 6.50s dwell removed must have 0 same-area pumps (got \(noMidDwellRes.metrics.pumps))")
        // #127: the shorter hold may zoom out across 7.5–9.5 s; it must then rest at full frame >= ~1 s.
        let noMidDwellFullFrame = shortestFullFrameGap(noMidDwellRes.camera, duration: noMidDwellLog.video.duration) ?? .infinity
        check(noMidDwellFullFrame >= 0.95,
              "panel-hover-clicks-29s with 6.50s dwell removed never zooms back in after < 1 s of full frame (got \(noMidDwellFullFrame))")

        // All three sensitivities produce 0 pumps and satisfy invariants
        for sens in ZoomSensitivity.allCases {
            let cfg = ZoomPlannerConfig.forSensitivity(sens, zoomLevel: 1.8, style: .clicks)
            let sRes = evaluatePlannerScenario(scen, config: cfg)
            check(sRes.metrics.pumps == 0, "panel-hover-clicks-29s at \(sens.rawValue) must have 0 pumps (got \(sRes.metrics.pumps))")
            verifyPlannerAndCameraInvariants(label: "Real panel-29s-\(sens.rawValue)", log: log, config: cfg)
        }
    }

    // Real fixture 2: topbar-hover-nav-26s (2940x1912, 14 clicks incl. y=0 top edge and bottom jumps)
    do {
        let data = try Data(contentsOf: fixturesDir.appending(path: "topbar-hover-nav-26s.events.json"))
        let log = try RecordingEventLog.decodeJSON(data)
        let scen = PlannerEvalScenario(
            id: "real-topbar-26s",
            name: "Real topbar-hover-nav-26s",
            log: log,
            activeWindows: [(0.75, 2.75), (7.59, 9.00), (22.47, 24.20)]
        )
        let res = evaluatePlannerScenario(scen)
        let m = res.metrics
        print("  Eval \(scen.id): segs=\(m.segmentCount), zoomIns=\(m.zoomIns), pumps=\(m.pumps)")
        verifyPlannerAndCameraInvariants(label: "Real topbar-26s", log: log)

        check(m.pumps == 0, "topbar-hover-nav-26s must have 0 pumps (got \(m.pumps))")
        check(res.segments.count <= 4,
              "topbar-hover-nav-26s must produce far fewer segments than old planner's 9 (got \(res.segments.count))")

        // Camera rect stays strictly inside [0, 1] across all top-edge click windows
        let topEdgeWindows: [(Double, Double)] = [(8.0, 9.0), (12.0, 13.0), (16.0, 17.0)]
        let topEdgeInside = topEdgeWindows.allSatisfy { start, end in
            sampleFraction(from: start, to: end, step: 0.1) { ts in
                let r = res.camera.cameraRect(at: ts)
                return r.x >= -1e-9 && r.y >= -1e-9 && r.x + r.width <= 1.0 + 1e-9 && r.y + r.height <= 1.0 + 1e-9
            } >= 0.999
        }
        check(topEdgeInside, "topbar-hover-nav-26s camera rect must stay strictly inside frame around y=0 clicks")

        // Wide top↔bottom clicks (12.4–18.5 s) stay in a 1.25x overview instead of dropping clicks
        let midOverviewFraction = sampleFraction(from: 12.4, to: 18.5, step: 0.1) {
            let z = res.camera.cameraRect(at: $0).zoomLevel
            return z >= 1.20 && z <= 1.35
        }
        check(midOverviewFraction >= 0.95,
              "topbar-hover-nav-26s Clicks only must hold 1.25x overview across 12.4–18.5 s instead of dropping clicks (got \(Int(midOverviewFraction * 100))%)")

        // Still ~1.8x around 1.5–3.0 s and ramps smoothly toward ~1.8x around 22.5–25.0 s
        let earlyZoomedFraction = sampleFraction(from: 1.5, to: 3.0, step: 0.1) {
            res.camera.cameraRect(at: $0).zoomLevel >= 1.75
        }
        check(earlyZoomedFraction >= 0.85,
              "topbar-hover-nav-26s must stay near 1.8x during 1.5–3.0 s (got \(Int(earlyZoomedFraction * 100))%)")

        let lateZoomedFraction = sampleFraction(from: 23.0, to: 25.0, step: 0.1) {
            res.camera.cameraRect(at: $0).zoomLevel >= 1.60
        }
        let lateMeanZoom = sampleMean(from: 23.0, to: 25.0, step: 0.1) {
            res.camera.cameraRect(at: $0).zoomLevel
        }
        check(lateZoomedFraction >= 0.80 && lateMeanZoom >= 1.65,
              "topbar-hover-nav-26s must zoom back in near 1.8x during 23.0–25.0 s (frac=\(Int(lateZoomedFraction * 100))%, mean=\(lateMeanZoom))")

        // Nearby clicks in the top bar (22.47s at x=0.611 and 23.67s at x=0.400) share one segment and pan leftward
        let segAt225 = res.segments.first { $0.contains(time: 22.47) }
        let segAt237 = res.segments.first { $0.contains(time: 23.67) }
        check(segAt225 != nil && segAt225?.id == segAt237?.id,
              "topbar-hover-nav-26s nearby top-bar clicks (22.47s & 23.67s) must share one zoom segment")
        // #43: both top-bar clicks fit one shot, so the camera holds instead of panning between them.
        let rectAt2247 = res.camera.cameraRect(at: 22.47)
        let rectAt2367 = res.camera.cameraRect(at: 23.67)
        check(abs(rectAt2247.center.x - rectAt2367.center.x) < 1e-3 && abs(rectAt2247.center.y - rectAt2367.center.y) < 1e-3,
              "topbar-hover-nav-26s holds one shot across the 22.47 s and 23.67 s top-bar clicks")
        check(rectAt2367.x <= 0.400 && rectAt2367.x + rectAt2367.width >= 0.611,
              "topbar-hover-nav-26s frames both top-bar clicks (x=0.611 and x=0.400)")

        // Reaches <= 1.02x at least 0.3 s before EOF and stays unzoomed to the end
        let outroUnzoomedFraction = sampleFraction(from: log.video.duration - 0.3, to: log.video.duration, step: 0.05) {
            res.camera.cameraRect(at: $0).zoomLevel <= 1.02
        }
        check(outroUnzoomedFraction >= 0.999,
              "topbar-hover-nav-26s must reach <= 1.02x at least 0.3 s before end (zoom at end-0.3s=\(res.camera.cameraRect(at: log.video.duration - 0.3).zoomLevel))")

        for sens in ZoomSensitivity.allCases {
            let cfg = ZoomPlannerConfig.forSensitivity(sens, zoomLevel: 1.8, style: .clicks)
            let sRes = evaluatePlannerScenario(scen, config: cfg)
            check(sRes.metrics.pumps == 0, "topbar-hover-nav-26s at \(sens.rawValue) must have 0 pumps (got \(sRes.metrics.pumps))")
        }
    }

    // Real fixture 3: window-mode-clicks-16s (1480x1250 window mode with negative-y outside clicks)
    do {
        let data = try Data(contentsOf: fixturesDir.appending(path: "window-mode-clicks-16s.events.json"))
        let log = try RecordingEventLog.decodeJSON(data)
        let clicksCfg = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: 1.8, style: .clicks)
        let segments = ZoomPlanner.plan(log: log, config: clicksCfg)
        let camera = ZoomCameraTimeline(
            duration: log.video.duration,
            videoSize: CGSize(width: log.video.width, height: log.video.height),
            segments: segments,
            cursorSamples: log.cursorSamples
        )
        verifyPlannerAndCameraInvariants(label: "Real window-16s", log: log, config: clicksCfg)
        check(!segments.isEmpty, "window-mode-clicks-16s must plan zoom for inside drags/scrolls/clicks")
        check(segments.allSatisfy { $0.endTime < 13.0 },
              "window-mode-clicks-16s outside clicks at 13.40s & 14.74s (y < 0) must be ignored (last end=\(segments.last?.endTime ?? 0))")
        check(camera.cameraRect(at: 13.8).zoomLevel < 1.05 && camera.cameraRect(at: 15.2).zoomLevel < 1.05,
              "window-mode-clicks-16s camera stays unzoomed during outside clicks")
    }

    // Synthetic 10-minute log must NOT collapse into one 600 s segment at 1.2x
    do {
        var events: [RecordingEventLog.InputEvent] = []
        var t = 2.0
        var idx = 0
        while t < 596.0 {
            let x = (idx % 2 == 0) ? 300.0 : 2600.0
            let y = (idx % 3 == 0) ? 250.0 : 1650.0
            events.append(.mouseDown(t: t, x: x, y: y, button: .left, clickCount: 1, inside: true))
            events.append(.mouseUp(t: t + 0.08, x: x, y: y, button: .left, inside: true))
            t += 2.5
            idx += 1
        }
        let tenMinLog = makeTestLog(width: 2940, height: 1912, duration: 600.0, fps: 60, cursorSamples: [], events: events)
        let tenMinSegs = ZoomPlanner.plan(log: tenMinLog)
        let maxSegDur = tenMinSegs.map { $0.endTime - $0.startTime }.max() ?? 0.0
        let minSegZoom = tenMinSegs.map(\.zoomLevel).min() ?? 0.0
        check(tenMinSegs.count >= 10 && maxSegDur <= 20.0 && minSegZoom >= ZoomPlannerConfig.default.minAdaptiveZoomLevel - 1e-9,
              "10-min log must split into bounded sessions (segs=\(tenMinSegs.count), maxDur=\(maxSegDur), minZoom=\(minSegZoom))")
    }

    // MARK: Synthetic Regression Scenarios (a)-(e)

    // Scenario (a): hover nav items one by one, ~0.8 s each (items ~64 px apart vertically)
    let navYsA: [Double] = [244, 308, 372, 436, 500, 564, 628, 692]
    var kfsA: [(t: Double, x: Double, y: Double)] = [(0.0, 1470, 956), (0.4, 1470, 956)]
    var activeA: [(Double, Double)] = []
    var tA = 0.90
    for (idx, ny) in navYsA.enumerated() {
        kfsA.append((tA, 2540, ny))
        kfsA.append((tA + 0.80, 2540, ny))
        activeA.append((tA, tA + 0.80))
        if idx + 1 < navYsA.count { tA += 1.00 }
    }
    kfsA.append((14.0, 2540, navYsA.last!))
    let scenA = PlannerEvalScenario(
        id: "(a)",
        name: "Hover nav items (~0.8 s each)",
        log: makeTestLog(
            width: 2940,
            height: 1912,
            duration: 14.0,
            fps: 60,
            cursorSamples: buildSmoothCursorPath(duration: 14.0, keyframes: kfsA, jitterAmplitudePx: 1.5),
            events: []
        ),
        activeWindows: activeA
    )

    // Scenario (b): click pairs 2-3 s apart on the same spot
    let scenB = PlannerEvalScenario(
        id: "(b)",
        name: "Click pairs 2-3 s apart",
        log: makeTestLog(
            width: 1920,
            height: 1080,
            duration: 20.0,
            fps: 60,
            cursorSamples: buildSmoothCursorPath(
                duration: 20.0,
                keyframes: [
                    (0.0, 960, 540),
                    (1.4, 960, 540),
                    (1.95, 1280, 420),
                    (11.4, 1280, 420),
                    (11.95, 560, 680),
                    (20.0, 560, 680),
                ],
                jitterAmplitudePx: 1.0
            ),
            events: [
                .mouseDown(t: 2.00, x: 1280, y: 420, button: .left, clickCount: 1, inside: true),
                .mouseUp(t: 2.10, x: 1280, y: 420, button: .left, inside: true),
                .mouseDown(t: 4.45, x: 1280, y: 420, button: .left, clickCount: 1, inside: true),
                .mouseUp(t: 4.55, x: 1280, y: 420, button: .left, inside: true),
                .mouseDown(t: 12.00, x: 560, y: 680, button: .left, clickCount: 1, inside: true),
                .mouseUp(t: 12.10, x: 560, y: 680, button: .left, inside: true),
                .mouseDown(t: 14.80, x: 560, y: 680, button: .left, clickCount: 1, inside: true),
                .mouseUp(t: 14.90, x: 560, y: 680, button: .left, inside: true),
            ]
        ),
        activeWindows: [(2.00, 2.50), (4.45, 4.95), (12.00, 12.50), (14.80, 15.30)]
    )

    // Scenario (c): 29 s mixed live session (2940x1912 @2x, 64 px nav item spacing)
    let navYsC: [Double] = [244, 308, 372, 436, 500, 436, 372, 308]
    var kfsC: [(t: Double, x: Double, y: Double)] = [(0.0, 1470, 956), (0.35, 1470, 956)]
    var activeC: [(Double, Double)] = []
    var tC = 0.75
    for ny in navYsC {
        kfsC.append((tC, 2540, ny))
        kfsC.append((tC + 0.80, 2540, ny))
        activeC.append((tC, tC + 0.80))
        tC += 1.00
    }
    kfsC.append(contentsOf: [
        (t: 9.55, x: 2532.0, y: 602.0),
        (t: 17.85, x: 2532.0, y: 602.0),
        (t: 18.40, x: 1400.0, y: 440.0),
        (t: 22.65, x: 1400.0, y: 440.0),
        (t: 23.22, x: 2528.0, y: 806.0),
        (t: 29.0, x: 2528.0, y: 806.0),
    ])
    activeC.append(contentsOf: [
        (9.64, 10.14),
        (12.07, 12.57),
        (18.46, 18.96),
        (23.27, 23.77),
        (25.71, 26.21),
    ])
    let scenC = PlannerEvalScenario(
        id: "(c)",
        name: "29 s mixed live session",
        log: makeTestLog(
            width: 2940,
            height: 1912,
            duration: 29.0,
            fps: 60,
            cursorSamples: buildSmoothCursorPath(duration: 29.0, keyframes: kfsC, jitterAmplitudePx: 1.5),
            events: [
                .mouseDown(t: 9.64, x: 2532, y: 602, button: .left, clickCount: 1, inside: true),
                .mouseUp(t: 9.74, x: 2532, y: 602, button: .left, inside: true),
                .mouseDown(t: 12.07, x: 2532, y: 602, button: .left, clickCount: 1, inside: true),
                .mouseUp(t: 12.17, x: 2532, y: 602, button: .left, inside: true),
                .mouseDown(t: 18.46, x: 1400, y: 440, button: .left, clickCount: 1, inside: true),
                .mouseUp(t: 18.56, x: 1400, y: 440, button: .left, inside: true),
                .mouseDown(t: 23.27, x: 2528, y: 806, button: .left, clickCount: 1, inside: true),
                .mouseUp(t: 23.37, x: 2528, y: 806, button: .left, inside: true),
                .mouseDown(t: 25.71, x: 2528, y: 806, button: .left, clickCount: 1, inside: true),
                .mouseUp(t: 25.81, x: 2528, y: 806, button: .left, inside: true),
            ]
        ),
        activeWindows: activeC
    )

    // Scenario (d): single click
    let scenD = PlannerEvalScenario(
        id: "(d)",
        name: "Single click",
        log: makeTestLog(
            width: 1920,
            height: 1080,
            duration: 10.0,
            fps: 60,
            cursorSamples: buildSmoothCursorPath(
                duration: 10.0,
                keyframes: [(0.0, 400, 400), (1.9, 400, 400), (2.45, 960, 540), (10.0, 960, 540)]
            ),
            events: [
                .mouseDown(t: 2.50, x: 960, y: 540, button: .left, clickCount: 1, inside: true),
                .mouseUp(t: 2.60, x: 960, y: 540, button: .left, inside: true),
            ]
        ),
        activeWindows: [(2.50, 3.00)]
    )

    // Scenario (e): two far-apart clicks 8 s apart
    let scenE = PlannerEvalScenario(
        id: "(e)",
        name: "Two far-apart clicks (8 s apart)",
        log: makeTestLog(
            width: 1920,
            height: 1080,
            duration: 16.0,
            fps: 60,
            cursorSamples: buildSmoothCursorPath(
                duration: 16.0,
                keyframes: [
                    (0.0, 960, 540),
                    (1.4, 960, 540),
                    (1.95, 240, 180),
                    (9.35, 240, 180),
                    (9.95, 1680, 900),
                    (16.0, 1680, 900),
                ]
            ),
            events: [
                .mouseDown(t: 2.00, x: 240, y: 180, button: .left, clickCount: 1, inside: true),
                .mouseUp(t: 2.10, x: 240, y: 180, button: .left, inside: true),
                .mouseDown(t: 10.00, x: 1680, y: 900, button: .left, clickCount: 1, inside: true),
                .mouseUp(t: 10.10, x: 1680, y: 900, button: .left, inside: true),
            ]
        ),
        activeWindows: [(2.00, 2.50), (10.00, 10.50)]
    )

    let evalA = evaluatePlannerScenario(scenA)
    let evalB = evaluatePlannerScenario(scenB)
    let evalC = evaluatePlannerScenario(scenC)
    let evalD = evaluatePlannerScenario(scenD)
    let evalE = evaluatePlannerScenario(scenE)

    for (scen, res) in [(scenA, evalA), (scenB, evalB), (scenC, evalC), (scenD, evalD), (scenE, evalE)] {
        let m = res.metrics
        print("  Eval \(scen.id) \(scen.name): zoomIns=\(m.zoomIns), pumps=\(m.pumps), activeZoomed=\(String(format: "%.1f%%", m.activeTimeZoomedPercent)), longestIdle=\(String(format: "%.2fs", m.longestIdleWhileZoomedSeconds))")
        verifyPlannerAndCameraInvariants(label: "Eval \(scen.id)", log: scen.log)
    }

    // Acceptance assertions for (a)-(e)
    check(evalA.metrics.zoomIns == 1 && evalA.metrics.pumps == 0, "Scenario (a) hovers merge into 1 smooth session with 0 pumps")
    check(evalA.metrics.activeTimeZoomedPercent >= 90.0, "Scenario (a) spends >= 90% of active hover time zoomed")
    // #43: all hovered items fit one shot, so the camera holds it instead of trailing the cursor.
    check(abs(evalA.camera.cameraRect(at: 8.6).center.y - evalA.camera.cameraRect(at: 2.0).center.y) < 1e-3,
          "Scenario (a) camera holds one still shot across hovered nav items")
    checkApprox(evalA.camera.cameraRect(at: 13.5).zoomLevel, 1.0, tolerance: 0.02,
                "Scenario (a) zooms back out to full frame after idle")

    check(evalB.metrics.zoomIns == 2 && evalB.metrics.pumps == 0, "Scenario (b) click pairs produce 2 sessions and 0 pumps")
    check(evalB.camera.cameraRect(at: 9.5).zoomLevel < 1.05, "Scenario (b) zooms out during 7.5 s gap between pairs")

    check(evalC.metrics.pumps == 0, "Scenario (c) live mixed session has 0 pumps")
    check(evalC.metrics.zoomIns == 3, "Scenario (c) collapses nav hovers + 5 clicks into 3 clean sessions without cross-screen bridging (got \(evalC.metrics.zoomIns))")
    check(evalC.metrics.activeTimeZoomedPercent >= 90.0, "Scenario (c) zooms across hover + click active time")
    check(evalC.camera.cameraRect(at: 4.0).zoomLevel > 1.5, "Scenario (c) is zoomed in during 0-9 s nav hover")
    check(evalC.camera.cameraRect(at: 16.8).zoomLevel < 1.05, "Scenario (c) zooms out cleanly during 6.4 s gap (12.07 -> 18.46)")

    check(evalD.metrics.zoomIns == 1 && evalD.metrics.pumps == 0, "Scenario (d) single click zooms in and out once")
    check(evalD.camera.cameraRect(at: 3.5).zoomLevel > 1.7, "Scenario (d) settles near 1.8x")
    check(evalD.camera.cameraRect(at: 7.5).zoomLevel < 1.05, "Scenario (d) zooms back out after idle")

    check(evalE.metrics.zoomIns == 2 && evalE.metrics.pumps == 0, "Scenario (e) far clicks 8 s apart produce 2 zoom-ins and 0 pumps")
    check(evalE.camera.cameraRect(at: 6.8).zoomLevel < 1.05, "Scenario (e) zooms all the way out between the two clicks")

    // Dwell edge cases (Clicks only): initial rest, slow idle drift, and a lone dwell must NOT start a session
    let clicksMedium = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: 1.8, style: .clicks)
    let initialRestLog = makeTestLog(
        width: 1920,
        height: 1080,
        duration: 6.0,
        fps: 60,
        cursorSamples: buildSmoothCursorPath(duration: 6.0, keyframes: [(0.0, 960, 540), (6.0, 960, 540)], jitterAmplitudePx: 2.0),
        events: []
    )
    check(ZoomPlanner.plan(log: initialRestLog, config: clicksMedium).isEmpty, "Cursor resting at initial position must not trigger dwell zoom")
    check(ZoomPlanner.plan(log: initialRestLog).isEmpty, "Cursor resting at initial position must not trigger Follow zoom")

    // Slow idle drift (~0.012 norm/s) across 4 s -> never exceeds approach speed
    let slowDriftLog = makeTestLog(
        width: 1920,
        height: 1080,
        duration: 8.0,
        fps: 60,
        cursorSamples: buildSmoothCursorPath(duration: 8.0, keyframes: [(0.0, 500, 500), (4.0, 580, 520), (8.0, 580, 520)]),
        events: []
    )
    check(ZoomPlanner.plan(log: slowDriftLog, config: clicksMedium).isEmpty, "Slow idle cursor drift must not trigger dwell zoom")
    check(ZoomPlanner.plan(log: slowDriftLog).isEmpty, "Slow idle cursor drift must not trigger Follow zoom")

    // Lone fast move + rest with no second local dwell must NOT start a Clicks-only session
    let loneDwellLog = makeTestLog(
        width: 1920,
        height: 1080,
        duration: 8.0,
        fps: 60,
        cursorSamples: buildSmoothCursorPath(
            duration: 8.0,
            keyframes: [(0.0, 300, 300), (1.0, 300, 300), (1.6, 1400, 700), (8.0, 1400, 700)]
        ),
        events: []
    )
    check(ZoomPlanner.plan(log: loneDwellLog, config: clicksMedium).isEmpty, "A lone dwell without a scanning pattern or active session must not trigger Clicks-only zoom")

    // Drag trigger tracks mouseDown -> travel -> mouseUp
    let dragLog = makeTestLog(
        width: 1920,
        height: 1080,
        duration: 8.0,
        fps: 60,
        cursorSamples: buildSmoothCursorPath(
            duration: 8.0,
            keyframes: [(0.0, 300, 300), (1.0, 300, 300), (2.4, 1300, 700), (8.0, 1300, 700)]
        ),
        events: [
            .mouseDown(t: 1.0, x: 300, y: 300, button: .left, clickCount: 1, inside: true),
            .mouseUp(t: 2.4, x: 1300, y: 700, button: .left, inside: true),
        ]
    )
    let dragSegs = ZoomPlanner.plan(log: dragLog, config: clicksMedium)
    check(dragSegs.count == 1 && dragSegs[0].source == .drag, "Drag gesture emits a .drag zoom segment")
    if let dragSeg = dragSegs.first {
        check(dragSeg.focusKeyframes.count >= 2, "Drag segment records pan keyframes along drag path")
        checkApprox(dragSeg.endTime, 2.4 + clicksMedium.idleZoomOutSeconds, tolerance: 0.05,
                    "Drag segment holds until mouseUp + idleZoomOutSeconds")
    }
    verifyPlannerAndCameraInvariants(label: "Drag", log: dragLog, config: clicksMedium)

    // Scroll burst triggers zoom; single tiny accidental tick does not
    let tinyScrollLog = makeTestLog(
        duration: 6.0,
        events: [.scroll(t: 2.0, x: 960, y: 540, deltaX: 0, deltaY: 2.0, isPrecise: true, inside: true)]
    )
    check(ZoomPlanner.plan(log: tinyScrollLog, config: clicksMedium).isEmpty, "Tiny accidental scroll tick must not trigger zoom")
    check(ZoomPlanner.plan(log: tinyScrollLog).isEmpty, "Tiny accidental scroll tick must not trigger Follow zoom")

    let scrollBurstLog = makeTestLog(
        duration: 8.0,
        events: [
            .scroll(t: 2.0, x: 960, y: 540, deltaX: 0, deltaY: -8.0, isPrecise: true, inside: true),
            .scroll(t: 2.1, x: 960, y: 540, deltaX: 0, deltaY: -10.0, isPrecise: true, inside: true),
            .scroll(t: 2.2, x: 960, y: 540, deltaX: 0, deltaY: -9.0, isPrecise: true, inside: true),
        ]
    )
    let scrollSegs = ZoomPlanner.plan(log: scrollBurstLog, config: clicksMedium)
    check(scrollSegs.count == 1 && scrollSegs[0].source == .scroll, "Intentional scroll burst emits a .scroll zoom segment")

    // Big jump far-and-soon adapts zoom down via sliding window without dropping below minAdaptiveZoomLevel
    let bigJumpLog = makeTestLog(
        duration: 10.0,
        events: [
            .mouseDown(t: 1.0, x: 200, y: 200, button: .left, clickCount: 1, inside: true),
            .mouseDown(t: 2.8, x: 1700, y: 880, button: .left, clickCount: 1, inside: true),
        ]
    )
    let bigJumpSegs = ZoomPlanner.plan(log: bigJumpLog, config: .forSensitivity(.medium, zoomLevel: 2.2, style: .clicks))
    check(bigJumpSegs.count == 1, "Big jump far-and-soon stays in 1 panning session")
    if let seg = bigJumpSegs.first {
        check(seg.focusKeyframes.count >= 2, "Big jump session records focus keyframes")
        check(seg.zoomLevel < 2.2 && seg.zoomLevel >= ZoomPlannerConfig.defaultMinAdaptiveZoomLevel - 1e-9,
              "Spread-out opposite-corner session adapts zoom into [1.25, 2.2) (got \(seg.zoomLevel))")
    }
    verifyPlannerAndCameraInvariants(label: "BigJump", log: bigJumpLog, config: .forSensitivity(.medium, zoomLevel: 2.2, style: .clicks))

    // Sensitivity scaling (.low, .medium, .high) all satisfy invariants and 0 pumps on Scenario (c)
    for sens in ZoomSensitivity.allCases {
        let cfg = ZoomPlannerConfig.forSensitivity(sens, zoomLevel: 1.8, style: .clicks)
        let res = evaluatePlannerScenario(scenC, config: cfg)
        check(res.metrics.pumps == 0, "Scenario (c) at \(sens.rawValue) sensitivity must have 0 pumps (got \(res.metrics.pumps))")
        verifyPlannerAndCameraInvariants(label: "ScenC-\(sens.rawValue)", log: scenC.log, config: cfg)
    }

    // Short middle low-zoom bounce (< anti-pump gap) holds steady at minAdaptiveZoomLevel instead of pumping or whipping
    let shortBounceLog = makeTestLog(
        width: 1920,
        height: 1080,
        duration: 12.0,
        fps: 60,
        cursorSamples: [],
        events: [
            .mouseDown(t: 1.0, x: 300, y: 200, button: .left, clickCount: 1, inside: true),
            .mouseUp(t: 1.08, x: 300, y: 200, button: .left, inside: true),
            .mouseDown(t: 3.1, x: 1850, y: 40, button: .left, clickCount: 1, inside: true),
            .mouseUp(t: 3.18, x: 1850, y: 40, button: .left, inside: true),
            .mouseDown(t: 3.6, x: 1800, y: 1040, button: .left, clickCount: 1, inside: true),
            .mouseUp(t: 3.68, x: 1800, y: 1040, button: .left, inside: true),
            .mouseDown(t: 4.1, x: 1850, y: 40, button: .left, clickCount: 1, inside: true),
            .mouseUp(t: 4.18, x: 1850, y: 40, button: .left, inside: true),
            .mouseDown(t: 6.2, x: 320, y: 220, button: .left, clickCount: 1, inside: true),
            .mouseUp(t: 6.28, x: 320, y: 220, button: .left, inside: true),
        ]
    )
    let shortBounceRes = evaluatePlannerScenario(
        PlannerEvalScenario(id: "short-bounce", name: "Short middle bounce", log: shortBounceLog, activeWindows: [(1.0, 1.5), (6.2, 6.7)])
    )
    check(shortBounceRes.metrics.pumps == 0, "Short middle bounce must respect anti-pump with 0 pumps (got \(shortBounceRes.metrics.pumps))")
    verifyPlannerAndCameraInvariants(label: "ShortMiddleBounce", log: shortBounceLog)

    // Deterministic tie-breaking on simultaneous unclosed mouseDowns with different buttons
    let tiedDownsA = makeTestLog(
        duration: 8.0,
        events: [
            .mouseDown(t: 2.0, x: 400, y: 300, button: .left, clickCount: 1, inside: true),
            .mouseDown(t: 2.0, x: 1400, y: 700, button: .right, clickCount: 1, inside: true),
        ]
    )
    let tiedDownsB = makeTestLog(
        duration: 8.0,
        events: [
            .mouseDown(t: 2.0, x: 1400, y: 700, button: .right, clickCount: 1, inside: true),
            .mouseDown(t: 2.0, x: 400, y: 300, button: .left, clickCount: 1, inside: true),
        ]
    )
    check(ZoomPlanner.plan(log: tiedDownsA) == ZoomPlanner.plan(log: tiedDownsB),
          "Simultaneous unclosed mouseDowns must tie-break deterministically by button raw value")

    // NaN / Infinity safety
    let badInputLog = makeTestLog(
        duration: 8.0,
        cursorSamples: [
            .init(t: .nan, x: 100, y: 100, inside: true),
            .init(t: 1.0, x: .infinity, y: 200, inside: true),
            .init(t: 2.0, x: 960, y: 540, inside: true),
        ],
        events: [
            .mouseDown(t: .nan, x: 100, y: 100, button: .left, clickCount: 1, inside: true),
            .mouseDown(t: 2.0, x: .nan, y: 540, button: .left, clickCount: 1, inside: true),
            .mouseDown(t: 2.5, x: 960, y: 540, button: .left, clickCount: 1, inside: true),
        ]
    )
    verifyPlannerAndCameraInvariants(label: "NonFiniteInputs", log: badInputLog)
    verifyPlannerAndCameraInvariants(label: "NonFiniteInputs-Follow", log: badInputLog, config: .default)
}

// MARK: - F8f Follow Cursor & Never-Drop-Clicks Tests (#41)

private struct BakedCameraMetrics {
    let zoomIns: Int
    let bakedPumps: Int
    let zoomedSharePercent: Double
    let cursorInViewPercent: Double
    let clicksZoomed: Int
    let clicksR1Pass: Int
    let totalInsideClicks: Int
    let meanCenterSpeedWhileZoomed: Double
    let maxZoomDeltaPerSecond: Double
    let maxVerticalReversalsPer2s: Int
    let endZoom: Double
}

private func isPointInCameraRectWithMargin(
    _ nx: Double,
    _ ny: Double,
    _ rect: CameraRect,
    margin: Double = 0.05
) -> Bool {
    let mx = rect.width * margin
    let my = rect.height * margin
    let reqLeft = max(0.0, nx - mx)
    let reqRight = min(1.0, nx + mx)
    let reqTop = max(0.0, ny - my)
    let reqBottom = min(1.0, ny + my)
    let leftTol = reqLeft == 0.0 ? 0.015 : 1e-6
    let rightTol = reqRight == 1.0 ? 0.015 : 1e-6
    let topTol = reqTop == 0.0 ? 0.015 : 1e-6
    let bottomTol = reqBottom == 1.0 ? 0.015 : 1e-6
    return rect.x <= reqLeft + leftTol
        && (rect.x + rect.width) >= reqRight - rightTol
        && rect.y <= reqTop + topTol
        && (rect.y + rect.height) >= reqBottom - bottomTol
}

private func evaluateBakedCameraMetrics(
    log: RecordingEventLog,
    segments: [ZoomSegment],
    activeSpan: (start: Double, end: Double)? = nil
) -> (camera: ZoomCameraTimeline, metrics: BakedCameraMetrics) {
    let duration = log.video.duration
    let width = Double(log.video.width)
    let height = Double(log.video.height)
    let camera = ZoomCameraTimeline(
        duration: duration,
        videoSize: CGSize(width: width, height: height),
        segments: segments,
        cursorSamples: log.cursorSamples
    )

    let rate = 60.0
    let dt = 1.0 / rate
    let steps = max(1, Int(ceil(duration * rate)))
    let sortedSamples = log.cursorSamples
        .filter { $0.t.isFinite && $0.x.isFinite && $0.y.isFinite }
        .sorted { $0.t < $1.t }

    var cursorIdx = 0
    var latestCursor: (x: Double, y: Double, inside: Bool)?

    var times: [Double] = []
    var zooms: [Double] = []
    var centerYs: [Double] = []
    times.reserveCapacity(steps + 1)
    zooms.reserveCapacity(steps + 1)
    centerYs.reserveCapacity(steps + 1)

    var zoomIns = 0
    var bakedPumps = 0
    var wasZoomed = false
    var droppedBelow11At: Double?
    var zoomedInsideCursorFrames = 0
    var cursorInViewFrames = 0
    var activeSpanFrames = 0
    var activeSpanZoomedFrames = 0
    var prevCenter: (x: Double, y: Double)?
    var speedSum = 0.0
    var speedCount = 0

    for step in 0...steps {
        let t = min(Double(step) * dt, duration)
        while cursorIdx < sortedSamples.count && sortedSamples[cursorIdx].t <= t {
            let s = sortedSamples[cursorIdx]
            let inside = s.inside && s.x >= 0 && s.x <= width && s.y >= 0 && s.y <= height
            latestCursor = (s.x / width, s.y / height, inside)
            cursorIdx += 1
        }
        let rect = camera.cameraRect(at: t)
        let z = rect.zoomLevel
        times.append(t)
        zooms.append(z)
        centerYs.append(rect.center.y)

        let zoomed = z >= 1.2
        if zoomed && !wasZoomed {
            zoomIns += 1
            if let dropT = droppedBelow11At, (t - dropT) < 3.0 {
                bakedPumps += 1
            }
            droppedBelow11At = nil
        }
        if z < 1.1 && droppedBelow11At == nil && zoomIns > 0 {
            droppedBelow11At = t
        }

        if let span = activeSpan {
            if t >= span.start && t <= span.end {
                activeSpanFrames += 1
                if zoomed { activeSpanZoomedFrames += 1 }
            }
        } else {
            activeSpanFrames += 1
            if zoomed { activeSpanZoomedFrames += 1 }
        }

        if zoomed {
            if let c = latestCursor, c.inside {
                zoomedInsideCursorFrames += 1
                if isPointInCameraRectWithMargin(c.x, c.y, rect, margin: 0.05) {
                    cursorInViewFrames += 1
                }
            }
            if let pc = prevCenter {
                speedSum += hypot(rect.center.x - pc.x, rect.center.y - pc.y) / dt
                speedCount += 1
            }
            prevCenter = (rect.center.x, rect.center.y)
        } else {
            prevCenter = nil
        }
        wasZoomed = zoomed
    }

    var maxZoomDelta1s = 0.0
    for seg in segments {
        let prevAdjacent = segments.contains { abs($0.endTime - seg.startTime) <= 0.05 && $0.id != seg.id }
        let nextAdjacent = segments.contains { abs($0.startTime - seg.endTime) <= 0.05 && $0.id != seg.id }
        let intStart = prevAdjacent ? seg.startTime : seg.startTime + 0.75
        let intEnd = nextAdjacent ? seg.endTime : seg.endTime - 0.75
        guard intEnd - intStart > 1.0 else { continue }
        let s0 = max(0, Int(ceil(intStart * rate)))
        let s1 = min(zooms.count - 61, Int(floor((intEnd - 1.0) * rate)))
        if s0 <= s1 {
            for i in s0...s1 {
                maxZoomDelta1s = max(maxZoomDelta1s, abs(zooms[i + 60] - zooms[i]))
            }
        }
    }

    var reversalTimes: [Double] = []
    var lastDir = 0
    for i in 1..<times.count {
        guard zooms[i] >= 1.2 && zooms[i - 1] >= 1.2 else {
            lastDir = 0
            continue
        }
        let vy = (centerYs[i] - centerYs[i - 1]) / dt
        if abs(vy) >= 0.02 {
            let dir = vy > 0 ? 1 : -1
            if lastDir != 0 && dir != lastDir {
                reversalTimes.append(times[i])
            }
            lastDir = dir
        }
    }
    var maxRevIn2s = 0
    for i in reversalTimes.indices {
        var count = 0
        for j in i..<reversalTimes.count where reversalTimes[j] - reversalTimes[i] <= 2.0 {
            count += 1
        }
        maxRevIn2s = max(maxRevIn2s, count)
    }

    var totalInsideClicks = 0
    var clicksZoomed = 0
    var clicksR1Pass = 0
    for event in log.events {
        if case let .mouseDown(t, x, y, _, _, inside) = event,
           inside, x >= 0, x <= width, y >= 0, y <= height {
            totalInsideClicks += 1
            let rect = camera.cameraRect(at: t)
            let okZoom = rect.zoomLevel >= 1.2
            let okRect = isPointInCameraRectWithMargin(x / width, y / height, rect, margin: 0.05)
            if okZoom { clicksZoomed += 1 }
            if okZoom && okRect { clicksR1Pass += 1 }
        }
    }

    let metrics = BakedCameraMetrics(
        zoomIns: zoomIns,
        bakedPumps: bakedPumps,
        zoomedSharePercent: activeSpanFrames > 0 ? Double(activeSpanZoomedFrames) / Double(activeSpanFrames) * 100.0 : 0.0,
        cursorInViewPercent: zoomedInsideCursorFrames > 0 ? Double(cursorInViewFrames) / Double(zoomedInsideCursorFrames) * 100.0 : 100.0,
        clicksZoomed: clicksZoomed,
        clicksR1Pass: clicksR1Pass,
        totalInsideClicks: totalInsideClicks,
        meanCenterSpeedWhileZoomed: speedCount > 0 ? speedSum / Double(speedCount) : 0.0,
        maxZoomDeltaPerSecond: maxZoomDelta1s,
        maxVerticalReversalsPer2s: maxRevIn2s,
        endZoom: zooms.last ?? 1.0
    )
    return (camera, metrics)
}

private func testFollowCursorAndClicksOnlyIssue41() throws {
    print("Running testFollowCursorAndClicksOnlyIssue41...")

    let followConfig = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: 1.8, style: .follow)
    let clicksConfig = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: 1.8, style: .clicks)
    let fixturesDir = recordingFixturesDirectory()

    // 1. ZoomStyle & Codable backward compatibility
    check(AppPreferences.defaultRecordingZoomStyle == .clicks, "Default recordingZoomStyle must be .clicks")
    check(ZoomPlannerConfig.default.style == .follow, "ZoomPlannerConfig.default style must be .follow")
    do {
        let unknownStyle = try JSONDecoder().decode(ZoomStyle.self, from: Data("\"unknown_future_style\"".utf8))
        check(unknownStyle == .follow, "Unknown ZoomStyle JSON value must decode to .follow (got \(unknownStyle))")
        let encodedClicks = try JSONEncoder().encode(ZoomStyle.clicks)
        let decodedClicks = try JSONDecoder().decode(ZoomStyle.self, from: encodedClicks)
        check(decodedClicks == .clicks, "ZoomStyle.clicks round-trips through JSON")

        // Legacy ZoomPlannerConfig JSON without `style` key decodes cleanly to `.follow`
        let encodedConfig = try JSONEncoder().encode(clicksConfig)
        var configDict = try JSONSerialization.jsonObject(with: encodedConfig) as? [String: Any] ?? [:]
        configDict.removeValue(forKey: "style")
        let legacyConfigData = try JSONSerialization.data(withJSONObject: configDict)
        let decodedLegacyConfig = try JSONDecoder().decode(ZoomPlannerConfig.self, from: legacyConfigData)
        check(decodedLegacyConfig.style == .follow, "Legacy ZoomPlannerConfig JSON without style decodes to .follow")

        // Legacy RecordingExportConfig JSON without `style` inside `plannerConfig` decodes cleanly
        let encodedExport = try JSONEncoder().encode(RecordingExportConfig.default)
        var exportDict = try JSONSerialization.jsonObject(with: encodedExport) as? [String: Any] ?? [:]
        if var plannerDict = exportDict["plannerConfig"] as? [String: Any] {
            plannerDict.removeValue(forKey: "style")
            exportDict["plannerConfig"] = plannerDict
        }
        let legacyExportData = try JSONSerialization.data(withJSONObject: exportDict)
        let decodedLegacyExport = try JSONDecoder().decode(RecordingExportConfig.self, from: legacyExportData)
        check(decodedLegacyExport.plannerConfig.style == .follow, "Legacy RecordingExportConfig JSON without plannerConfig.style decodes to .follow")
    }

    // 2. Clicks only synthetic: cursor sweeps 10 s with no click/scroll/typing and no dwell -> full frame
    do {
        let sweepOnlyLog = makeTestLog(
            width: 1920,
            height: 1080,
            duration: 12.0,
            fps: 60,
            cursorSamples: buildSmoothCursorPath(
                duration: 12.0,
                keyframes: [
                    (0.0, 200, 300),
                    (2.5, 1700, 300),
                    (5.0, 1700, 800),
                    (7.5, 200, 800),
                    (10.0, 1500, 400),
                    (12.0, 1500, 400),
                ]
            ),
            events: []
        )
        let segs = ZoomPlanner.plan(log: sweepOnlyLog, config: clicksConfig)
        let (cam, _) = evaluateBakedCameraMetrics(log: sweepOnlyLog, segments: segs)
        check(segs.isEmpty, "Clicks only: cursor sweep-only with no dwell must emit 0 segments (got \(segs.count))")
        let maxZ = sampleMean(from: 0.0, to: 12.0, step: 0.1) { cam.cameraRect(at: $0).zoomLevel }
        check(maxZ < 1.05, "Clicks only: cursor sweep-only stays full frame (mean=\(maxZ))")
    }

    // 3. Follow synthetic: still 0-5 s then sweeps 5-10 s (no clicks) -> full frame until 5.0, zoomed by 5.4, zoomed through 10, full frame by 13.5
    do {
        let stillThenSweepLog = makeTestLog(
            width: 1920,
            height: 1080,
            duration: 16.0,
            fps: 60,
            cursorSamples: buildSmoothCursorPath(
                duration: 16.0,
                keyframes: [
                    (0.0, 320, 540),
                    (5.0, 320, 540),
                    (7.5, 1100, 540),
                    (10.0, 1560, 540),
                    (16.0, 1560, 540),
                ]
            ),
            events: []
        )
        let segs = ZoomPlanner.plan(log: stillThenSweepLog, config: followConfig)
        let (cam, m) = evaluateBakedCameraMetrics(log: stillThenSweepLog, segments: segs)
        verifyPlannerAndCameraInvariants(label: "Follow-StillThenSweep", log: stillThenSweepLog, config: followConfig)
        let maxBefore5 = (0...300).map { cam.cameraRect(at: Double($0) / 60.0).zoomLevel }.max() ?? 1.0
        // #127: purposeful motion alone never opens a Follow zoom; with no click, drag, scroll or
        // typing the sweep stays at full frame.
        let maxOverall = (0...960).map { cam.cameraRect(at: Double($0) / 60.0).zoomLevel }.max() ?? 1.0
        check(maxBefore5 < 1.05, "Follow still-then-sweep: full frame until 5.0 (maxBefore5=\(maxBefore5))")
        check(segs.isEmpty && maxOverall < 1.05, "Follow still-then-sweep: motion alone never zooms (segments \(segs.count), max zoom \(maxOverall))")
        check(m.zoomIns == 0 && m.bakedPumps == 0, "Follow still-then-sweep: 0 zoom-ins, 0 pumps (zoomIns=\(m.zoomIns), pumps=\(m.bakedPumps))")
    }

    // 4. Follow synthetic: jitter-only (< 0.005 frame) -> never zooms
    do {
        var jitterSamples: [RecordingEventLog.CursorSample] = []
        for i in 0...600 {
            let t = Double(i) / 60.0
            // ±0.004 frame amplitude (< 0.005)
            let x = 960.0 + sin(t * 29.0) * (1920.0 * 0.004)
            let y = 540.0 + cos(t * 23.0) * (1080.0 * 0.004)
            jitterSamples.append(.init(t: t, x: x, y: y, inside: true))
        }
        let jitterLog = makeTestLog(width: 1920, height: 1080, duration: 10.0, fps: 60, cursorSamples: jitterSamples, events: [])
        let segs = ZoomPlanner.plan(log: jitterLog, config: followConfig)
        check(segs.isEmpty, "Follow jitter-only (< 0.005 frame) must never zoom (got \(segs.count) segments)")
    }

    // 5. Follow synthetic: R3 gap bridging (< 3.0 s bridged; long >= 3.0 s idle zooms out with 0 pumps)
    do {
        let gapBridgeLog = makeTestLog(
            width: 1920,
            height: 1080,
            duration: 18.0,
            fps: 60,
            cursorSamples: buildSmoothCursorPath(
                duration: 18.0,
                keyframes: [
                    (0.0, 400, 400),
                    (2.0, 700, 400),
                    (4.5, 700, 400), // 2.5 s idle (< 3.0 s -> must bridge!)
                    (6.5, 1100, 600),
                    (13.0, 1100, 600), // 6.5 s idle (>= 3.0 s -> zooms out!)
                    (14.5, 1500, 700),
                    (18.0, 1500, 700),
                ]
            ),
            // #127: motion only extends a span a click opened, so each burst opens with a click.
            events: [
                .mouseDown(t: 0.05, x: 400, y: 400, button: .left, clickCount: 1, inside: true),
                .mouseDown(t: 4.55, x: 700, y: 400, button: .left, clickCount: 1, inside: true),
                .mouseDown(t: 13.05, x: 1100, y: 600, button: .left, clickCount: 1, inside: true),
            ]
        )
        let segs = ZoomPlanner.plan(log: gapBridgeLog, config: followConfig)
        let (cam, m) = evaluateBakedCameraMetrics(log: gapBridgeLog, segments: segs)
        check(m.bakedPumps == 0, "Follow gap bridging must have 0 pumps (got \(m.bakedPumps))")
        check(cam.cameraRect(at: 3.5).zoomLevel >= 1.2, "Follow bridges 2.5 s idle gap without zooming out")
        check(cam.cameraRect(at: 10.5).zoomLevel < 1.05, "Follow zooms out during 6.5 s idle gap")
        check(m.zoomIns == 2, "Follow splits around 6.5 s idle gap into 2 zoom-ins (got \(m.zoomIns))")
    }

    // 6. Real fixture: topbar-hover-nav-26s (Clicks only & Follow)
    do {
        let data = try Data(contentsOf: fixturesDir.appending(path: "topbar-hover-nav-26s.events.json"))
        let log = try RecordingEventLog.decodeJSON(data)

        // Clicks only
        let cSegs = ZoomPlanner.plan(log: log, config: clicksConfig)
        let (cCam, cM) = evaluateBakedCameraMetrics(log: log, segments: cSegs, activeSpan: (0.75, 23.67))
        verifyPlannerAndCameraInvariants(label: "Issue41-topbar-clicks", log: log, config: clicksConfig)
        print("  Issue41 topbar [clicks]: zoomIns=\(cM.zoomIns), pumps=\(cM.bakedPumps), activeZoomed=\(String(format: "%.1f%%", cM.zoomedSharePercent)), cursorInView=\(String(format: "%.1f%%", cM.cursorInViewPercent)), clicksR1=\(cM.clicksR1Pass)/\(cM.totalInsideClicks), meanSpeed=\(String(format: "%.3f", cM.meanCenterSpeedWhileZoomed)), maxZDelta1s=\(String(format: "%.3f", cM.maxZoomDeltaPerSecond))")

        check(cM.zoomIns == 2, "topbar [clicks]: exactly 2 zoom-ins (got \(cM.zoomIns))")
        check(cM.clicksR1Pass == cM.totalInsideClicks, "topbar [clicks]: R1 every click zoomed >= 1.2x with >= 5% margin (\(cM.clicksR1Pass)/\(cM.totalInsideClicks))")
        // #127: hold after the 8.49 s click is now ~0.5–1.2 s (was 1.8 s), so the first session ends by ~9.7 s.
        check(cCam.cameraRect(at: 0.75).zoomLevel >= 1.2 && cCam.cameraRect(at: 8.9).zoomLevel >= 1.2, "topbar [clicks]: zoomed 0.75 -> ~8.9")
        let fullFrameMid = sampleFraction(from: 10.8, to: 11.9, step: 0.1) { cCam.cameraRect(at: $0).zoomLevel < 1.05 }
        check(fullFrameMid >= 0.85, "topbar [clicks]: full frame stretch inside 10.5–12.0 (frac=\(fullFrameMid))")
        let overview124_185 = sampleFraction(from: 12.4, to: 18.5, step: 0.1) {
            let z = cCam.cameraRect(at: $0).zoomLevel
            return z >= 1.2 && z <= 1.35
        }
        check(overview124_185 >= 0.95, "topbar [clicks]: 1.25x overview during 12.4–18.5 (frac=\(overview124_185))")
        check(cM.meanCenterSpeedWhileZoomed <= 0.25, "topbar [clicks]: R4 mean speed <= 0.25 (got \(cM.meanCenterSpeedWhileZoomed))")
        // #43 replaces R4's 0.3x/s zoom-rate and vertical-reversal limits with shot rules (decisive >= 0.3x cuts, >= 1 s still between moves), checked in testShotCameraIssue43.
        check(cM.endZoom < 1.05, "topbar [clicks]: R6 ends at full frame (got \(cM.endZoom))")

        // Follow cursor (default)
        let fSegs = ZoomPlanner.plan(log: log, config: followConfig)
        let (fCam, fM) = evaluateBakedCameraMetrics(log: log, segments: fSegs, activeSpan: (0.0, 25.4))
        verifyPlannerAndCameraInvariants(label: "Issue41-topbar-follow", log: log, config: followConfig)
        print("  Issue41 topbar [follow]: zoomIns=\(fM.zoomIns), pumps=\(fM.bakedPumps), activeZoomed=\(String(format: "%.1f%%", fM.zoomedSharePercent)), cursorInView=\(String(format: "%.1f%%", fM.cursorInViewPercent)), clicksR1=\(fM.clicksR1Pass)/\(fM.totalInsideClicks), meanSpeed=\(String(format: "%.3f", fM.meanCenterSpeedWhileZoomed)), maxZDelta1s=\(String(format: "%.3f", fM.maxZoomDeltaPerSecond)), maxVertRev2s=\(fM.maxVerticalReversalsPer2s)")

        check(fM.zoomIns == 1 && fM.bakedPumps == 0, "topbar [follow]: 1 zoom-in, 0 pumps (zoomIns=\(fM.zoomIns), pumps=\(fM.bakedPumps))")
        check(fCam.cameraRect(at: 0.4).zoomLevel >= 1.2, "topbar [follow]: zoomed by 0.4 (got \(fCam.cameraRect(at: 0.4).zoomLevel))")
        let continuousFraction = sampleFraction(from: 0.4, to: 25.4, step: 0.1) { fCam.cameraRect(at: $0).zoomLevel >= 1.2 }
        check(continuousFraction >= 0.999, "topbar [follow]: continuously zoomed 0.4 -> 25.4 (frac=\(continuousFraction))")
        check(fM.zoomedSharePercent >= 80.0, "topbar [follow]: zoomed >= 80% of active span (got \(fM.zoomedSharePercent)%)")
        let maxZ124_185 = sampleFraction(from: 12.4, to: 18.5, step: 0.1) { fCam.cameraRect(at: $0).zoomLevel <= 1.4 }
        check(maxZ124_185 >= 0.999, "topbar [follow]: zoom <= 1.4x during 12.4–18.5")
        check(fM.cursorInViewPercent >= 95.0, "topbar [follow]: cursor in view >= 95% (got \(fM.cursorInViewPercent)%)")
        check(fM.clicksR1Pass == fM.totalInsideClicks, "topbar [follow]: R1 every click zoomed >= 1.2x with >= 5% margin (\(fM.clicksR1Pass)/\(fM.totalInsideClicks))")
        check(fM.meanCenterSpeedWhileZoomed <= 0.25, "topbar [follow]: R4 mean speed <= 0.25 (got \(fM.meanCenterSpeedWhileZoomed))")
        // #43 replaces R4's 0.3x/s zoom-rate and vertical-reversal limits with shot rules (decisive >= 0.3x cuts, >= 1 s still between moves), checked in testShotCameraIssue43.
        check(fM.endZoom < 1.05, "topbar [follow]: R6 ends at full frame (got \(fM.endZoom))")
    }

    // 7. Real fixture: panel-hover-clicks-29s (Clicks only & Follow)
    do {
        let data = try Data(contentsOf: fixturesDir.appending(path: "panel-hover-clicks-29s.events.json"))
        let log = try RecordingEventLog.decodeJSON(data)

        // Clicks only
        let cSegs = ZoomPlanner.plan(log: log, config: clicksConfig)
        let (cCam, cM) = evaluateBakedCameraMetrics(log: log, segments: cSegs, activeSpan: (3.6, 27.5))
        verifyPlannerAndCameraInvariants(label: "Issue41-panel-clicks", log: log, config: clicksConfig)
        print("  Issue41 panel  [clicks]: zoomIns=\(cM.zoomIns), pumps=\(cM.bakedPumps), activeZoomed=\(String(format: "%.1f%%", cM.zoomedSharePercent)), cursorInView=\(String(format: "%.1f%%", cM.cursorInViewPercent)), clicksR1=\(cM.clicksR1Pass)/\(cM.totalInsideClicks), meanSpeed=\(String(format: "%.3f", cM.meanCenterSpeedWhileZoomed)), maxZDelta1s=\(String(format: "%.3f", cM.maxZoomDeltaPerSecond)), maxVertRev2s=\(cM.maxVerticalReversalsPer2s)")

        check(cM.zoomIns == 2 && cM.bakedPumps == 0, "panel [clicks]: 2 zoom-ins, 0 pumps (zoomIns=\(cM.zoomIns), pumps=\(cM.bakedPumps))")
        check(cM.clicksR1Pass == cM.totalInsideClicks, "panel [clicks]: R1 every click (\(cM.clicksR1Pass)/\(cM.totalInsideClicks))")
        if let first = cSegs.first, let last = cSegs.last {
            // #43 predictive cut: the zoom-in now starts one move (<= 0.8 s) + leadIn before main's 3.585 start and has landed by it.
            check(first.startTime >= 3.585 - 0.8 - clicksConfig.leadInSeconds - 0.15 && first.startTime <= 3.585 + 0.15,
                  "panel [clicks]: first segment starts one move ahead of main's 3.585 (got \(first.startTime))")
            checkApprox(cCam.cameraRect(at: 3.585 + clicksConfig.leadInSeconds).zoomLevel, 1.8, tolerance: 0.01, "panel [clicks]: zoomed in by main's start + leadIn")
            // #127: main's ends minus the shorter hold (1.8 s -> idleZoomOutSeconds).
            let holdDelta = 1.8 - clicksConfig.idleZoomOutSeconds
            checkApprox(first.endTime, 13.865 - holdDelta, tolerance: 0.15, "panel [clicks]: first segment end matches main minus the shorter hold ±0.15 s")
            checkApprox(last.endTime, 27.509 - holdDelta, tolerance: 0.15, "panel [clicks]: last segment end matches main minus the shorter hold ±0.15 s")
        }
        check(cCam.cameraRect(at: 16.0).zoomLevel < 1.05, "panel [clicks]: full frame during 14.5–18 s gap")
        check(cM.meanCenterSpeedWhileZoomed <= 0.25, "panel [clicks]: R4 mean speed <= 0.25")
        // #43 replaces R4's 0.3x/s zoom-rate and vertical-reversal limits with shot rules (decisive >= 0.3x cuts, >= 1 s still between moves), checked in testShotCameraIssue43.
        check(cM.endZoom < 1.05, "panel [clicks]: R6 ends at full frame")

        // Follow cursor (default)
        let fSegs = ZoomPlanner.plan(log: log, config: followConfig)
        let (fCam, fM) = evaluateBakedCameraMetrics(log: log, segments: fSegs, activeSpan: (1.2, 28.0))
        verifyPlannerAndCameraInvariants(label: "Issue41-panel-follow", log: log, config: followConfig)
        print("  Issue41 panel  [follow]: zoomIns=\(fM.zoomIns), pumps=\(fM.bakedPumps), activeZoomed=\(String(format: "%.1f%%", fM.zoomedSharePercent)), cursorInView=\(String(format: "%.1f%%", fM.cursorInViewPercent)), clicksR1=\(fM.clicksR1Pass)/\(fM.totalInsideClicks), meanSpeed=\(String(format: "%.3f", fM.meanCenterSpeedWhileZoomed)), maxZDelta1s=\(String(format: "%.3f", fM.maxZoomDeltaPerSecond)), maxVertRev2s=\(fM.maxVerticalReversalsPer2s)")

        // #127: hovering no longer opens a Follow zoom and the hold is shorter, so Follow zooms in at the
        // first click (9.64 s) and zooms out across the 14.5–18 s gap like Clicks only.
        check(fM.zoomIns == 2 && fM.bakedPumps == 0, "panel [follow]: 2 zoom-ins, 0 pumps (zoomIns=\(fM.zoomIns), pumps=\(fM.bakedPumps))")
        let fullBefore9 = sampleFraction(from: 0.0, to: 8.5, step: 0.05) { fCam.cameraRect(at: $0).zoomLevel < 1.05 }
        check(fullBefore9 >= 0.999, "panel [follow]: full frame while only hovering before the first click")
        check(fCam.cameraRect(at: 16.0).zoomLevel < 1.05, "panel [follow]: full frame during 14.5–18 s gap")
        // #43 reverses R5's overview-during-big-moves: "split into more shots instead of zooming out to
        // fit everything". The cursor-in-view check below guards those moves instead.
        check(fM.cursorInViewPercent >= 95.0, "panel [follow]: cursor in view >= 95% (got \(fM.cursorInViewPercent)%)")
        check(fM.clicksR1Pass == fM.totalInsideClicks, "panel [follow]: R1 every click (\(fM.clicksR1Pass)/\(fM.totalInsideClicks))")
        check(fM.meanCenterSpeedWhileZoomed <= 0.25, "panel [follow]: R4 mean speed <= 0.25")
        check(fM.endZoom < 1.05, "panel [follow]: R6 ends at full frame")
    }

    // 8. Real fixture: window-mode-clicks-16s (Clicks only & Follow)
    do {
        let data = try Data(contentsOf: fixturesDir.appending(path: "window-mode-clicks-16s.events.json"))
        let log = try RecordingEventLog.decodeJSON(data)

        // Clicks only
        let cSegs = ZoomPlanner.plan(log: log, config: clicksConfig)
        let (cCam, cM) = evaluateBakedCameraMetrics(log: log, segments: cSegs, activeSpan: (1.4, 10.1))
        verifyPlannerAndCameraInvariants(label: "Issue41-window-clicks", log: log, config: clicksConfig)
        print("  Issue41 window [clicks]: zoomIns=\(cM.zoomIns), pumps=\(cM.bakedPumps), activeZoomed=\(String(format: "%.1f%%", cM.zoomedSharePercent)), cursorInView=\(String(format: "%.1f%%", cM.cursorInViewPercent)), clicksR1=\(cM.clicksR1Pass)/\(cM.totalInsideClicks), meanSpeed=\(String(format: "%.3f", cM.meanCenterSpeedWhileZoomed)), maxZDelta1s=\(String(format: "%.3f", cM.maxZoomDeltaPerSecond))")

        check(cM.zoomIns == 1 && cM.bakedPumps == 0, "window [clicks]: 1 zoom-in, 0 pumps (zoomIns=\(cM.zoomIns), pumps=\(cM.bakedPumps))")
        check(cM.clicksR1Pass == cM.totalInsideClicks, "window [clicks]: R1 every inside click (\(cM.clicksR1Pass)/\(cM.totalInsideClicks))")
        let cZoomed = sampleFraction(from: 1.4, to: 10.1, step: 0.1) { cCam.cameraRect(at: $0).zoomLevel >= 1.2 }
        check(cZoomed >= 0.999, "window [clicks]: zoomed 1.4 -> 10.1")
        let cFullEnd = sampleFraction(from: 12.5, to: log.video.duration, step: 0.1) { cCam.cameraRect(at: $0).zoomLevel < 1.05 }
        check(cFullEnd >= 0.999, "window [clicks]: full frame from <= 12.5 to end (frac=\(cFullEnd))")
        check(cM.endZoom < 1.05, "window [clicks]: R6 ends at full frame")

        // Follow cursor (default)
        let fSegs = ZoomPlanner.plan(log: log, config: followConfig)
        let (fCam, fM) = evaluateBakedCameraMetrics(log: log, segments: fSegs, activeSpan: (0.0, 10.05))
        verifyPlannerAndCameraInvariants(label: "Issue41-window-follow", log: log, config: followConfig)
        print("  Issue41 window [follow]: zoomIns=\(fM.zoomIns), pumps=\(fM.bakedPumps), activeZoomed=\(String(format: "%.1f%%", fM.zoomedSharePercent)), cursorInView=\(String(format: "%.1f%%", fM.cursorInViewPercent)), clicksR1=\(fM.clicksR1Pass)/\(fM.totalInsideClicks), meanSpeed=\(String(format: "%.3f", fM.meanCenterSpeedWhileZoomed)), maxZDelta1s=\(String(format: "%.3f", fM.maxZoomDeltaPerSecond)), maxVertRev2s=\(fM.maxVerticalReversalsPer2s)")

        check(fM.zoomIns == 1 && fM.bakedPumps == 0, "window [follow]: 1 zoom-in, 0 pumps (zoomIns=\(fM.zoomIns), pumps=\(fM.bakedPumps))")
        // #127: the zoom-in lands before the first click (1.40 s) instead of on the motion before it.
        check(fCam.cameraRect(at: 1.2).zoomLevel >= 1.2, "window [follow]: zoomed by 1.2 (got \(fCam.cameraRect(at: 1.2).zoomLevel))")
        let fZoomed = sampleFraction(from: 1.2, to: 10.05, step: 0.1) { fCam.cameraRect(at: $0).zoomLevel >= 1.2 }
        check(fZoomed >= 0.999, "window [follow]: continuous through 10.05")
        let fFullEnd = sampleFraction(from: 13.0, to: log.video.duration, step: 0.1) { fCam.cameraRect(at: $0).zoomLevel < 1.05 }
        check(fFullEnd >= 0.999, "window [follow]: full frame from <= 13.0 to end (frac=\(fFullEnd))")
        check(fM.cursorInViewPercent >= 95.0, "window [follow]: cursor in view >= 95% (got \(fM.cursorInViewPercent)%)")
        check(fM.clicksR1Pass == fM.totalInsideClicks, "window [follow]: R1 every inside click (\(fM.clicksR1Pass)/\(fM.totalInsideClicks))")
        check(fM.meanCenterSpeedWhileZoomed <= 0.25, "window [follow]: R4 mean speed <= 0.25")
        check(fM.endZoom < 1.05, "window [follow]: R6 ends at full frame")
    }
}

// MARK: - F8g Shot-Based Camera Tests (#43)

private struct ShotCameraMove {
    let start: Double
    let end: Double
    let startZoom: Double
    let endZoom: Double
    let zoomReversals: Int
}

private struct ShotCameraMetrics {
    let moves: [ShotCameraMove]
    let creepingPercent: Double
    let intraSessionZoomChanges: Int
    let smallZoomChanges: Int
    let maxZoomReversalsInMove: Int
    let minMoveDuration: Double
    let maxMoveDuration: Double
    let minStillnessBetweenMoves: Double
    let clicksStill: Int
    let clicksInFrame: Int
    let totalInsideClicks: Int
}

/// #43 "Done when" metrics on the baked 60 Hz camera. Move = center speed > 0.02 frame/s or
/// |zoom rate| > 0.03x/s; still = center speed < 0.005 and |zoom rate| < 0.01x/s.
private func evaluateShotCameraMetrics(log: RecordingEventLog, camera: ZoomCameraTimeline) -> ShotCameraMetrics {
    let width = Double(log.video.width)
    let height = Double(log.video.height)
    let duration = log.video.duration
    let rate = 60.0
    let steps = max(1, Int(ceil(duration * rate)))
    var times: [Double] = [0.0]
    var rects: [CameraRect] = [camera.cameraRect(at: 0.0)]
    var speeds: [Double] = [0.0]
    var zoomRates: [Double] = [0.0]
    for step in 1...steps {
        let t = min(Double(step) / rate, duration)
        let r = camera.cameraRect(at: t)
        let dt = max(1e-6, t - times[step - 1])
        let prev = rects[step - 1]
        speeds.append(hypot(r.center.x - prev.center.x, r.center.y - prev.center.y) / dt)
        zoomRates.append((r.zoomLevel - prev.zoomLevel) / dt)
        times.append(t)
        rects.append(r)
    }
    func isStill(_ i: Int) -> Bool { speeds[i] < 0.005 && abs(zoomRates[i]) < 0.01 }

    var moves: [ShotCameraMove] = []
    var inMove = false
    var startIdx = 0
    var zoomSign = 0
    var reversals = 0
    func closeMove(at endIdx: Int) {
        moves.append(ShotCameraMove(
            start: times[startIdx],
            end: times[endIdx],
            startZoom: rects[startIdx].zoomLevel,
            endZoom: rects[endIdx].zoomLevel,
            zoomReversals: reversals
        ))
    }
    for i in 1..<times.count {
        let moving = speeds[i] > 0.02 || abs(zoomRates[i]) > 0.03
        if !inMove {
            guard moving else { continue }
            var s = i - 1
            while s > 0 && !isStill(s) { s -= 1 }
            inMove = true
            startIdx = s
            zoomSign = 0
            reversals = 0
        }
        if abs(zoomRates[i]) > 0.03 {
            let sign = zoomRates[i] > 0 ? 1 : -1
            if zoomSign != 0 && sign != zoomSign { reversals += 1 }
            zoomSign = sign
        }
        if isStill(i) {
            closeMove(at: i - 1)
            inMove = false
        }
    }
    if inMove { closeMove(at: times.count - 1) }

    var insideMove = [Bool](repeating: false, count: times.count)
    for move in moves {
        let a = Int((move.start * rate).rounded())
        let b = min(times.count - 1, Int((move.end * rate).rounded()))
        if a <= b { for k in a...b { insideMove[k] = true } }
    }
    var creeping = 0
    for i in 1..<times.count where !insideMove[i] && !isStill(i) { creeping += 1 }

    var intra = 0
    var small = 0
    for move in moves where move.startZoom >= 1.15 && move.endZoom >= 1.15 && abs(move.endZoom - move.startZoom) > 0.015 {
        intra += 1
        if abs(move.endZoom - move.startZoom) < 0.30 - 1e-3 { small += 1 }
    }
    var minStill = Double.infinity
    if moves.count >= 2 {
        let lastIsOutro = moves.last.map { $0.endZoom < 1.05 && $0.end >= duration - 2.0 } ?? false
        let limit = lastIsOutro ? moves.count - 1 : moves.count
        if limit >= 2 {
            for i in 1..<limit { minStill = min(minStill, moves[i].start - moves[i - 1].end) }
        }
    }

    var total = 0
    var still = 0
    var inFrame = 0
    for event in log.events {
        guard case let .mouseDown(t, x, y, _, _, inside) = event, inside, x >= 0, x <= width, y >= 0, y <= height else { continue }
        total += 1
        let idx = min(max(Int((t * rate).rounded()), 1), times.count - 1)
        if isStill(idx) { still += 1 }
        let r = camera.cameraRect(at: t)
        if r.zoomLevel >= 1.2 && isPointInCameraRectWithMargin(x / width, y / height, r, margin: 0.05) { inFrame += 1 }
    }

    return ShotCameraMetrics(
        moves: moves,
        creepingPercent: Double(creeping) / Double(max(1, times.count - 1)) * 100.0,
        intraSessionZoomChanges: intra,
        smallZoomChanges: small,
        maxZoomReversalsInMove: moves.map(\.zoomReversals).max() ?? 0,
        minMoveDuration: moves.map { $0.end - $0.start }.min() ?? 0.0,
        maxMoveDuration: moves.map { $0.end - $0.start }.max() ?? 0.0,
        minStillnessBetweenMoves: minStill,
        clicksStill: still,
        clicksInFrame: inFrame,
        totalInsideClicks: total
    )
}

/// Moves (from `evaluateShotCameraMetrics`) that overlap [from, to].
private func shotMoves(_ m: ShotCameraMetrics, overlapping from: Double, _ to: Double) -> [ShotCameraMove] {
    m.moves.filter { $0.end > from && $0.start < to }
}

private func testRecordingGapsIssue45() throws {
    print("Running testRecordingGapsIssue45...")
    let width = 1920.0
    let height = 1080.0

    // 1. Typing with key timing: click into a text area, then 10 s of key-downs every 0.15–0.3 s with
    //    the cursor still -> one still zoomed shot for the whole stretch, zoom-out >= 3 s after the last key.
    do {
        let clickT = 2.0
        let caret = (x: 0.42 * width, y: 0.55 * height)
        var keyTimes: [Double] = []
        var t = 2.6
        var step = 0
        while t <= 12.6 {
            keyTimes.append(t)
            t += [0.15, 0.22, 0.3, 0.18, 0.26][step % 5]
            step += 1
        }
        let lastKey = keyTimes.last ?? 12.6
        let duration = 22.0
        let samples = buildSmoothCursorPath(
            duration: duration,
            keyframes: [(0.0, 0.15 * width, 0.2 * height), (1.6, caret.x, caret.y), (duration, caret.x, caret.y)]
        )
        let events: [RecordingEventLog.InputEvent] =
            [.mouseDown(t: clickT, x: caret.x, y: caret.y, button: .left, clickCount: 1, inside: true),
             .mouseUp(t: clickT + 0.08, x: caret.x, y: caret.y, button: .left, inside: true)]
            + keyTimes.map { .keyDown(t: $0) }
        let log = makeTestLog(width: Int(width), height: Int(height), duration: duration, cursorSamples: samples, events: events)

        for style in [ZoomStyle.follow, .clicks] {
            let label = "#45 typing [\(style.rawValue)]"
            let config = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: 1.8, style: style)
            verifyPlannerAndCameraInvariants(label: label, log: log, config: config)
            let segments = ZoomPlanner.plan(log: log, config: config)
            let (camera, baked) = evaluateBakedCameraMetrics(log: log, segments: segments)
            let m = evaluateShotCameraMetrics(log: log, camera: camera)
            let typingStart = keyTimes[0]
            let holdEnd = lastKey + 3.0
            let zoomedThrough = sampleFraction(from: typingStart, to: holdEnd, step: 1.0 / 60.0) { camera.cameraRect(at: $0).zoomLevel >= 1.2 }
            let movesDuringTyping = shotMoves(m, overlapping: typingStart, holdEnd)
            let caretInFrame = sampleFraction(from: typingStart, to: lastKey, step: 0.1) {
                isPointInCameraRectWithMargin(caret.x / width, caret.y / height, camera.cameraRect(at: $0))
            }
            print("  \(label): moves=\(m.moves.map { String(format: "%.2f-%.2f %.2fx->%.2fx", $0.start, $0.end, $0.startZoom, $0.endZoom) }), zoomedThrough=\(zoomedThrough), caretInFrame=\(caretInFrame), zoomIns=\(baked.zoomIns)")
            check(zoomedThrough >= 0.999, "\(label): zoomed >= 1.2x from the first key until 3 s after the last key (frac=\(zoomedThrough))")
            check(movesDuringTyping.isEmpty, "\(label): camera still for the whole typing stretch (moves=\(movesDuringTyping.count))")
            check(caretInFrame >= 0.999, "\(label): caret area in frame while typing (frac=\(caretInFrame))")
            check(baked.zoomIns == 1 && baked.bakedPumps == 0, "\(label): one zoom-in, 0 pumps (zoomIns=\(baked.zoomIns), pumps=\(baked.bakedPumps))")
            check(camera.cameraRect(at: duration - 0.3).zoomLevel < 1.05, "\(label): back to full frame before the end")
            check(m.creepingPercent <= 2.0 && m.smallZoomChanges == 0, "\(label): no creeping or small zoom changes")
        }
    }

    // 2. Fast back-and-forth between two areas that one overview shot can hold -> one wider still shot
    //    instead of ping-pong pans.
    do {
        let a = (x: 0.14 * width, y: 0.18 * height)
        let b = (x: 0.76 * width, y: 0.78 * height)
        let clickTimes = [2.0, 3.6, 5.2, 6.8, 8.4, 10.0]
        var keyframes: [(t: Double, x: Double, y: Double)] = [(0.0, a.x, a.y)]
        var events: [RecordingEventLog.InputEvent] = []
        for (i, ct) in clickTimes.enumerated() {
            let p = i.isMultiple(of: 2) ? a : b
            keyframes.append((ct - 0.55, p.x, p.y))
            keyframes.append((ct + 0.25, p.x, p.y))
            events.append(.mouseDown(t: ct, x: p.x, y: p.y, button: .left, clickCount: 1, inside: true))
            events.append(.mouseUp(t: ct + 0.08, x: p.x, y: p.y, button: .left, inside: true))
        }
        let duration = 17.0
        keyframes.append((duration, b.x, b.y))
        let log = makeTestLog(
            width: Int(width), height: Int(height), duration: duration,
            cursorSamples: buildSmoothCursorPath(duration: duration, keyframes: keyframes),
            events: events
        )
        for style in [ZoomStyle.follow, .clicks] {
            let label = "#45 back-and-forth [\(style.rawValue)]"
            let config = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: 1.8, style: style)
            verifyPlannerAndCameraInvariants(label: label, log: log, config: config)
            let segments = ZoomPlanner.plan(log: log, config: config)
            let (camera, baked) = evaluateBakedCameraMetrics(log: log, segments: segments)
            let m = evaluateShotCameraMetrics(log: log, camera: camera)
            let stretchMoves = shotMoves(m, overlapping: clickTimes[1] - 0.6, clickTimes.last! + 0.5)
            print("  \(label): moves=\(m.moves.map { String(format: "%.2f-%.2f %.2fx->%.2fx", $0.start, $0.end, $0.startZoom, $0.endZoom) }), inFrame=\(m.clicksInFrame)/\(m.totalInsideClicks), zoomIns=\(baked.zoomIns)")
            check(stretchMoves.count <= 1, "\(label): <= 1 move across the back-and-forth stretch (got \(stretchMoves.count))")
            check(m.clicksInFrame == m.totalInsideClicks, "\(label): every click in a >= 1.2x frame with 5% margin (\(m.clicksInFrame)/\(m.totalInsideClicks))")
            check(m.clicksStill == m.totalInsideClicks, "\(label): camera still at every click (\(m.clicksStill)/\(m.totalInsideClicks))")
            check(m.smallZoomChanges == 0 && m.creepingPercent <= 2.0, "\(label): no zoom move < 0.3x, no creeping")
        }
    }

    // 3. topbar-hover-nav-26s 12.4–18.5 s: clicks alternate y=0 (top bar) and y≈0.98 (Dock). No frame at
    //    >= 1.2x (height <= 0.83) can hold both with the 5% margin, so the wide-shot rule must not fire
    //    and the cuts stay. Lock the geometry and the minimum: top, bottom, (middle), top, bottom, bottom
    //    needs 3 side switches, so <= 3 moves per mode inside the stretch.
    do {
        let data = try Data(contentsOf: recordingFixturesDirectory().appending(path: "topbar-hover-nav-26s.events.json"))
        let log = try RecordingEventLog.decodeJSON(data)
        let h = Double(log.video.height)
        let ys: [Double] = log.events.compactMap {
            guard case let .mouseDown(t, _, y, _, _, true) = $0, t >= 12.0, t <= 18.6 else { return nil }
            return y / h
        }
        let minY = ys.min() ?? 0.0
        let maxY = ys.max() ?? 0.0
        let overviewHeight = 1.0 / 1.2
        let margin = overviewHeight * 0.05
        let edgeTolerance = 0.015
        let neededHeight = min(1.0, maxY + margin) - max(0.0, minY - margin) - 2.0 * edgeTolerance
        check(ys.count == 6 && neededHeight > overviewHeight,
              "#45 topbar 12–18 s: clicks need height \(neededHeight) > \(overviewHeight), so no >= 1.2x wide shot fits")
        for style in [ZoomStyle.follow, .clicks] {
            let config = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: 1.8, style: style)
            let (camera, _) = evaluateBakedCameraMetrics(log: log, segments: ZoomPlanner.plan(log: log, config: config))
            let m = evaluateShotCameraMetrics(log: log, camera: camera)
            // The entry cut into the 12.4 s top-right shot starts before 12 s; count the pans after it.
            let stretch = m.moves.filter { $0.start >= 12.0 && $0.start < 18.0 }
            check(stretch.count <= 3, "#45 topbar 12–18 s [\(style.rawValue)]: <= 3 pans after the entry cut, the geometric minimum (got \(stretch.count))")
        }
    }
}

private func testShotCameraIssue43() throws {
    print("Running testShotCameraIssue43...")
    let fixturesDir = recordingFixturesDirectory()

    struct Expectation {
        let fixture: String
        /// Pan+zoom move cap from #43's table (main's Clicks only "Pan moves"); nil for the eval-only clips.
        let maxMoves: Int?
        let followZoomIns: Int
        let clicksZoomIns: Int
        /// #41 wants topbar Clicks only at full frame inside 10.5–12.0 between two sessions (trigger gap
        /// 8.49 -> 12.41 = 3.9 s), which the baked 3 s pump window counts as one; every other case is 0.
        var clicksBakedPumps = 0
    }
    let expectations: [Expectation] = [
        Expectation(fixture: "topbar-hover-nav-26s", maxMoves: 13, followZoomIns: 1, clicksZoomIns: 2, clicksBakedPumps: 1),
        // #127: Follow no longer zooms on hover motion, so it zooms around the two click groups like Clicks only.
        Expectation(fixture: "panel-hover-clicks-29s", maxMoves: 8, followZoomIns: 2, clicksZoomIns: 2),
        Expectation(fixture: "window-mode-clicks-16s", maxMoves: 7, followZoomIns: 1, clicksZoomIns: 1),
        Expectation(fixture: "finder-tutorial-clicks-25s", maxMoves: nil, followZoomIns: 1, clicksZoomIns: 1),
        // No key events (Input Monitoring off): typing looks idle, so two sessions in both modes.
        Expectation(fixture: "textedit-typing-27s", maxMoves: nil, followZoomIns: 2, clicksZoomIns: 2),
        // Clicks only: the click and scroll bursts are 8.2 s and 6.4 s apart (>= 3 s), so three sessions.
        Expectation(fixture: "finder-scroll-read-31s", maxMoves: nil, followZoomIns: 1, clicksZoomIns: 3),
        // #127: the 3.3 s click and the 18.8 s click are 15 s apart; Follow no longer holds through the motion between.
        Expectation(fixture: "cross-screen-wide-33s", maxMoves: nil, followZoomIns: 2, clicksZoomIns: 2),
    ]

    for exp in expectations {
        let data = try Data(contentsOf: fixturesDir.appending(path: "\(exp.fixture).events.json"))
        let log = try RecordingEventLog.decodeJSON(data)
        var moveCounts: [ZoomStyle: Int] = [:]

        for style in [ZoomStyle.follow, .clicks] {
            let label = "#43 \(exp.fixture) [\(style.rawValue)]"
            let config = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: 1.8, style: style)
            let segments = ZoomPlanner.plan(log: log, config: config)
            let (camera, baked) = evaluateBakedCameraMetrics(log: log, segments: segments)
            let m = evaluateShotCameraMetrics(log: log, camera: camera)
            moveCounts[style] = m.moves.count
            print("  \(label): moves=\(m.moves.count), intraZoom=\(m.intraSessionZoomChanges), smallZoom=\(m.smallZoomChanges), creep=\(String(format: "%.2f%%", m.creepingPercent)), moveDur=[\(String(format: "%.2f", m.minMoveDuration))..\(String(format: "%.2f", m.maxMoveDuration))], minStill=\(String(format: "%.2f", m.minStillnessBetweenMoves)), clicksStill=\(m.clicksStill)/\(m.totalInsideClicks), inFrame=\(m.clicksInFrame)/\(m.totalInsideClicks), cursorInView=\(String(format: "%.1f%%", baked.cursorInViewPercent)), zoomIns=\(baked.zoomIns), pumps=\(baked.bakedPumps)")

            if exp.fixture == "topbar-hover-nav-26s" || ProcessInfo.processInfo.environment["MACSNAP_MOVES"] != nil {
                print("    moves: " + m.moves.map { String(format: "%.2f-%.2f %.2fx->%.2fx", $0.start, $0.end, $0.startZoom, $0.endZoom) }.joined(separator: ", "))
            }
            check(m.creepingPercent <= 2.0, "\(label): creeping <= 2% (got \(m.creepingPercent)%)")
            check(m.maxZoomReversalsInMove == 0, "\(label): 0 zoom reversals inside any move (got \(m.maxZoomReversalsInMove))")
            check(m.smallZoomChanges == 0, "\(label): no zoom change < 0.3x between shots (got \(m.smallZoomChanges))")
            check(m.moves.allSatisfy { ($0.end - $0.start) >= 0.35 && ($0.end - $0.start) <= 0.8 },
                  "\(label): every move lasts 0.35–0.8 s (got \(m.minMoveDuration)..\(m.maxMoveDuration))")
            check(m.minStillnessBetweenMoves >= 1.0, "\(label): >= 1.0 s still between moves (got \(m.minStillnessBetweenMoves))")
            check(Double(m.clicksStill) >= 0.9 * Double(m.totalInsideClicks),
                  "\(label): camera still at >= 90% of clicks (\(m.clicksStill)/\(m.totalInsideClicks))")
            check(m.clicksInFrame == m.totalInsideClicks, "\(label): every click in frame with 5% margin (\(m.clicksInFrame)/\(m.totalInsideClicks))")
            if style == .follow {
                check(baked.cursorInViewPercent >= 95.0, "\(label): cursor in view >= 95% of zoomed time (got \(baked.cursorInViewPercent)%)")
            }
            if let maxMoves = exp.maxMoves {
                check(m.moves.count <= maxMoves, "\(label): moves <= \(maxMoves) (got \(m.moves.count))")
            }
            let expectedZoomIns = style == .follow ? exp.followZoomIns : exp.clicksZoomIns
            let expectedPumps = style == .follow ? 0 : exp.clicksBakedPumps
            check(baked.zoomIns == expectedZoomIns && baked.bakedPumps == expectedPumps,
                  "\(label): \(expectedZoomIns) zoom-in(s), \(expectedPumps) pumps (zoomIns=\(baked.zoomIns), pumps=\(baked.bakedPumps))")
            check(baked.endZoom < 1.05, "\(label): ends at full frame")
            if exp.fixture == "finder-scroll-read-31s" && style == .follow {
                check(m.moves.count <= 4, "\(label): row sweeps never chase, <= 4 moves (got \(m.moves.count))")
            }
            if exp.fixture == "finder-tutorial-clicks-25s" {
                check(m.intraSessionZoomChanges == 0, "\(label): one zoom level for the whole tutorial session (changes=\(m.intraSessionZoomChanges))")
            }
        }
        check((moveCounts[.follow] ?? .max) <= (moveCounts[.clicks] ?? 0),
              "#43 \(exp.fixture): Follow moves <= Clicks only moves (follow=\(moveCounts[.follow] ?? -1), clicks=\(moveCounts[.clicks] ?? -1))")
    }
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
    let duration = 10.0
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
    // Click #2 at t=8.0s right on the bottom-right indigo target card (center ~0.81, 0.75)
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
        } else if t < 7.4 {
            x = click1X
            y = click1Y
        } else if t < 8.0 {
            let u = (t - 7.4) / 0.6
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
        .mouseDown(t: 8.0, x: click2X, y: click2Y, button: .left, clickCount: 1, inside: true),
        .mouseUp(t: 8.12, x: click2X, y: click2Y, button: .left, inside: true),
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
    let zoomedOutFrame = try await generator.image(at: CMTime(seconds: 5.50, preferredTimescale: 600)).image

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

    let runnerA: RecordingPostStopModel.ExportRunner = { _, _, _, _, _, onProgress in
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

    let runner: RecordingPostStopModel.ExportRunner = { _, _, _, _, _, onProgress in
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

// MARK: - F8c Recording Editor Unit, E2E & Offscreen Snapshot Tests

private func testEditorTrimAndSegmentOperations() {
    print("Running testEditorTrimAndSegmentOperations...")

    // 1. Trim math & clamping
    let full = RecordingTrimRange.full(duration: 10.0)
    checkApprox(full.startTime, 0.0, "Full trim start")
    checkApprox(full.endTime, 10.0, "Full trim end")
    check(!full.isTrimmed(totalDuration: 10.0), "Full range is not trimmed")

    let trimmedStart = full.movingStart(to: 2.0, totalDuration: 10.0)
    checkApprox(trimmedStart.startTime, 2.0, "Trim start moves to 2.0")
    checkApprox(trimmedStart.duration, 8.0, "Trimmed duration is 8.0")
    check(trimmedStart.isTrimmed(totalDuration: 10.0), "Trimmed start reports isTrimmed == true")

    let trimmedBoth = trimmedStart.movingEnd(to: 6.5, totalDuration: 10.0)
    checkApprox(trimmedBoth.endTime, 6.5, "Trim end moves to 6.5")
    checkApprox(trimmedBoth.duration, 4.5, "Trimmed duration is 4.5")

    // Cannot collapse below minDurationSeconds
    let overStart = trimmedBoth.movingStart(to: 9.0, totalDuration: 10.0)
    checkApprox(overStart.startTime, 6.5 - RecordingTrimRange.minDurationSeconds, tolerance: 1e-4, "Trim start stops at end - minDuration")
    let underEnd = trimmedBoth.movingEnd(to: 0.5, totalDuration: 10.0)
    checkApprox(underEnd.endTime, 2.0 + RecordingTrimRange.minDurationSeconds, tolerance: 1e-4, "Trim end stops at start + minDuration")
    checkApprox(trimmedBoth.clampPlayhead(0.2), 2.0, "clampPlayhead clamps below start")
    checkApprox(trimmedBoth.clampPlayhead(9.9), 6.5, "clampPlayhead clamps above end")

    // 2. Sanitization, move, resize, add, delete
    let segA = ZoomSegment(id: UUID(), startTime: 1.0, endTime: 3.0, zoomLevel: 1.8, focus: ZoomFocusPoint(x: 0.25, y: 0.3), source: .click)
    let segB = ZoomSegment(id: UUID(), startTime: 6.0, endTime: 8.0, zoomLevel: 2.0, focus: ZoomFocusPoint(x: 0.75, y: 0.7), source: .typing)
    var project = RecordingEditProject(
        segments: [segB, segA],
        trimRange: .full(duration: 10.0)
    )
    project = project.clamped(to: 10.0)
    check(project.segments.count == 2, "Sanitize preserves two valid segments")
    check(project.segments[0].id == segA.id && project.segments[1].id == segB.id, "Sanitize sorts segments chronologically")

    // Move segA within gap; attempt to push into segB must clamp flush to segB.startTime
    let movedA = RecordingTimelineEditor.moveSegment(id: segA.id, toStartTime: 5.5, in: project, totalDuration: 10.0)
    checkApprox(movedA.segments[0].startTime, 4.0, tolerance: 1e-4, "Moving segment clamps against next segment")
    checkApprox(movedA.segments[0].endTime, 6.0, tolerance: 1e-4, "Moving segment preserves duration")

    // Move segA below 0 clamps to 0
    let movedZero = RecordingTimelineEditor.moveSegment(id: segA.id, toStartTime: -3.0, in: project, totalDuration: 10.0)
    checkApprox(movedZero.segments[0].startTime, 0.0, tolerance: 1e-4, "Move clamps to 0")
    checkApprox(movedZero.segments[0].endTime, 2.0, tolerance: 1e-4, "Move to 0 preserves duration")

    // Resize start/end edges
    let resizedStart = RecordingTimelineEditor.resizeSegmentStart(id: segB.id, to: 1.0, in: project, totalDuration: 10.0)
    checkApprox(resizedStart.segments[1].startTime, segA.endTime, tolerance: 1e-4, "Resize start cannot overlap previous segment")
    let resizedStartTooShort = RecordingTimelineEditor.resizeSegmentStart(id: segB.id, to: 7.95, in: project, totalDuration: 10.0)
    checkApprox(
        resizedStartTooShort.segments[1].endTime - resizedStartTooShort.segments[1].startTime,
        RecordingTimelineEditor.minSegmentDuration,
        tolerance: 1e-4,
        "Resize start enforces minSegmentDuration"
    )
    let resizedEnd = RecordingTimelineEditor.resizeSegmentEnd(id: segA.id, to: 9.0, in: project, totalDuration: 10.0)
    checkApprox(resizedEnd.segments[0].endTime, segB.startTime, tolerance: 1e-4, "Resize end cannot overlap next segment")

    // Add segment in gap between 3.0 and 6.0
    let (withAdded, inserted) = RecordingTimelineEditor.addSegment(
        at: 3.5,
        zoomLevel: 2.2,
        focus: ZoomFocusPoint(x: 0.4, y: 0.6),
        in: project,
        totalDuration: 10.0
    )
    check(inserted != nil, "Add segment inserts into free gap")
    check(withAdded.segments.count == 3, "Timeline now has 3 non-overlapping segments")
    if let inserted {
        check(inserted.source == .manual, "Inserted segment has .manual source")
        checkApprox(inserted.startTime, 3.5, tolerance: 1e-4, "Inserted segment starts at playhead")
        checkApprox(inserted.endTime, 5.5, tolerance: 1e-4, "Inserted segment uses default 2s duration")
        check(withAdded.segments[0].endTime <= withAdded.segments[1].startTime, "Segments remain non-overlapping (0..1)")
        check(withAdded.segments[1].endTime <= withAdded.segments[2].startTime, "Segments remain non-overlapping (1..2)")

        // Delete inserted segment
        let afterDelete = RecordingTimelineEditor.deleteSegment(id: inserted.id, in: withAdded)
        check(afterDelete.segments.count == 2, "Delete removes target segment")
    }

    // Add segment when playhead is inside an existing segment falls back to nearest free gap
    let (withFallbackAdd, fallbackInserted) = RecordingTimelineEditor.addSegment(
        at: 1.5,
        in: project,
        totalDuration: 10.0
    )
    check(fallbackInserted != nil && withFallbackAdd.segments.count == 3, "Add at occupied playhead places in nearest available gap")

    // Full timeline cannot insert another segment
    let fullSegment = ZoomSegment(startTime: 0.0, endTime: 10.0, zoomLevel: 1.8, focus: .center, source: .manual)
    let fullProject = RecordingEditProject(segments: [fullSegment], trimRange: .full(duration: 10.0))
    let (_, noneInserted) = RecordingTimelineEditor.addSegment(at: 5.0, in: fullProject, totalDuration: 10.0)
    check(noneInserted == nil, "Add returns nil when timeline has no free gap")

    // Zoom level & focus clamping + preview coordinate round-trip
    let updatedZoom = RecordingTimelineEditor.updateSegmentZoomLevel(id: segA.id, zoomLevel: 9.0, in: project)
    checkApprox(updatedZoom.segments[0].zoomLevel, RecordingTimelineEditor.maxZoomLevel, "Zoom clamps to maxZoomLevel")
    let updatedFocus = RecordingTimelineEditor.updateSegmentFocus(id: segA.id, focus: ZoomFocusPoint(x: -0.2, y: 1.5), in: project)
    checkApprox(updatedFocus.segments[0].focus.x, 0.0, "Focus X clamps to [0, 1]")
    checkApprox(updatedFocus.segments[0].focus.y, 1.0, "Focus Y clamps to [0, 1]")

    let cam = CameraRect.clamped(centerX: 0.4, centerY: 0.35, zoom: 2.0)
    let tap = ZoomFocusPoint(x: 0.75, y: 0.25)
    let mappedVideo = RecordingTimelineEditor.focusPointFromPreviewTap(normalizedPoint: tap, cameraRect: cam)
    let roundTrip = RecordingTimelineEditor.previewPoint(for: mappedVideo, cameraRect: cam)
    checkApprox(roundTrip.x, tap.x, tolerance: 1e-6, "Preview tap inverse-mapping X round-trips")
    checkApprox(roundTrip.y, tap.y, tolerance: 1e-6, "Preview tap inverse-mapping Y round-trips")

    // GIF config & naming
    let gifConfig = RecordingGIFExportConfig(maxWidth: 640, frameRate: 12, loopCount: 0)
    let gifSize = gifConfig.resolvedOutputSize(for: CGSize(width: 1920, height: 1080))
    check(Int(gifSize.width) == 640 && Int(gifSize.height) == 360, "GIF output size preserves 16:9 aspect (got \(gifSize))")
    let smallGIFSize = gifConfig.resolvedOutputSize(for: CGSize(width: 320, height: 180))
    check(Int(smallGIFSize.width) == 320 && Int(smallGIFSize.height) == 180, "GIF output does not upscale small video")
    check(gifConfig.estimatedFrameCount(forDuration: 4.0) == 48, "GIF frame count estimate 4s @ 12fps == 48")
    check(gifConfig.estimatedFrameCount(forDuration: 200.0) == RecordingGIFExportConfig.maxFrameCount, "GIF frame count respects cap")

    let master = URL(filePath: "/tmp/Demo.mp4")
    let gif1 = RecordingFileNaming.gifExportURL(for: master) { _ in false }
    check(gif1.lastPathComponent == "Demo.gif", "First GIF export name is Demo.gif")
    let gif2 = RecordingFileNaming.gifExportURL(for: master) { $0.lastPathComponent == "Demo.gif" }
    check(gif2.lastPathComponent == "Demo 2.gif", "Second GIF export avoids collision -> Demo 2.gif")
}

/// #128: smootherstep transitions, slower zoom-out, span-space zoom, one auto render path,
/// no truncated transitions, and old configs with removed planner keys still decode.
private func testZoomCameraFeelIssue128() throws {
    print("Running testZoomCameraFeelIssue128...")
    let size = CGSize(width: 1920, height: 1080)
    let duration = 20.0
    let autoSegments = [
        ZoomSegment(startTime: 1.0, endTime: 4.0, zoomLevel: 2.0, focus: ZoomFocusPoint(x: 0.3, y: 0.4), source: .click),
        ZoomSegment(
            startTime: 13.0, endTime: 17.0, zoomLevel: 2.2, focus: ZoomFocusPoint(x: 0.7, y: 0.6),
            focusKeyframes: [ZoomFocusKeyframe(time: 15.0, focus: ZoomFocusPoint(x: 0.4, y: 0.3))],
            source: .click
        ),
    ]
    let manual = ZoomSegment(startTime: 7.0, endTime: 10.0, zoomLevel: 2.5, focus: ZoomFocusPoint(x: 0.5, y: 0.5), source: .manual)
    let autoOnly = ZoomCameraTimeline(duration: duration, videoSize: size, segments: autoSegments, cursorSamples: [])
    let mixed = ZoomCameraTimeline(duration: duration, videoSize: size, segments: autoSegments + [manual], cursorSamples: [])

    // (a) One manual segment leaves auto motion outside its range ±0.5 s bit-identical.
    var mismatches = 0
    var manualDiffers = false
    var t = 0.0
    while t <= duration {
        let a = autoOnly.cameraRect(at: t), m = mixed.cameraRect(at: t)
        if t < manual.startTime - 0.5 || t > manual.endTime + 0.5 {
            if a != m { mismatches += 1 }
        } else if a != m {
            manualDiffers = true
        }
        t += 1.0 / 60.0
    }
    check(mismatches == 0, "#128: manual segment leaves auto rects outside its range ±0.5 s unchanged (\(mismatches) differ)")
    check(manualDiffers, "#128: manual segment still drives the camera inside its range")
    checkApprox(mixed.cameraRect(at: 8.5).zoomLevel, 2.5, tolerance: 0.02, "#128: manual segment settles on its zoom")

    // (b) No auto transition is shorter than minTransitionDuration, even with cuts 0.1 s apart.
    let crowded = [
        ZoomSegment(
            startTime: 1.0, endTime: 3.0, zoomLevel: 2.0, focus: ZoomFocusPoint(x: 0.3, y: 0.3),
            focusKeyframes: [
                ZoomFocusKeyframe(time: 1.1, focus: ZoomFocusPoint(x: 0.6, y: 0.6)),
                ZoomFocusKeyframe(time: 1.2, focus: ZoomFocusPoint(x: 0.4, y: 0.7)),
                ZoomFocusKeyframe(time: 2.0, focus: ZoomFocusPoint(x: 0.7, y: 0.3)),
            ],
            source: .click
        ),
        ZoomSegment(startTime: 3.1, endTime: 3.4, zoomLevel: 1.8, focus: ZoomFocusPoint(x: 0.2, y: 0.8), source: .click),
    ]
    let transitions = ZoomCameraTimeline.scheduledAutoTransitions(segments: crowded)
    check(!transitions.isEmpty, "#128: crowded cuts still schedule transitions")
    check(transitions.allSatisfy { $0.duration >= ZoomCameraTimeline.minTransitionDuration - 1e-9 },
          "#128: no auto transition shorter than minTransitionDuration (\(transitions.map(\.duration)))")
    check(zip(transitions, transitions.dropFirst()).allSatisfy { $0.start + $0.duration <= $1.start + 1e-9 },
          "#128: auto transitions never overlap")
    check(transitions.count < 6, "#128: earlier close cuts are skipped (\(transitions.count) transitions)")
    let crowdedCam = ZoomCameraTimeline(duration: 6.0, videoSize: size, segments: crowded, cursorSamples: [])
    checkApprox(crowdedCam.cameraRect(at: 5.9).width, 1.0, tolerance: 1e-9, "#128: crowded timeline ends on full frame")

    // (c) Zoom-out to full frame is slower than the matching zoom-in, within the clear cap.
    let spot = ZoomFocusPoint(x: 0.3, y: 0.4)
    let zoomIn = ZoomCameraTimeline.transitionDuration(fromCenter: .center, fromZoom: 1.0, toCenter: spot, toZoom: 2.0)
    let zoomOut = ZoomCameraTimeline.transitionDuration(fromCenter: spot, fromZoom: 2.0, toCenter: .center, toZoom: 1.0)
    checkApprox(zoomOut, zoomIn * ZoomCameraTimeline.zoomOutDurationFactor, tolerance: 1e-9, "#128: zoom-out is 1.25x the zoom-in")
    check(zoomOut > zoomIn, "#128: zoom-out takes longer than zoom-in")
    let bigOut = ZoomCameraTimeline.transitionDuration(fromCenter: ZoomFocusPoint(x: 0.9, y: 0.9), fromZoom: 3.0, toCenter: .center, toZoom: 1.0)
    check(bigOut <= ZoomCameraTimeline.maxZoomOutTransitionDuration + 1e-9, "#128: zoom-out stays under its cap (\(bigOut))")
    // Baked: the camera is still moving later after segment end than after segment start.
    let single = ZoomCameraTimeline(
        duration: 8.0, videoSize: size,
        segments: [ZoomSegment(startTime: 1.0, endTime: 4.0, zoomLevel: 2.0, focus: spot, source: .click)],
        cursorSamples: []
    )
    check(single.cameraRect(at: 1.0 + zoomIn + 0.02).width < 0.5 + 1e-9, "#128: baked zoom-in done after its duration")
    check(single.cameraRect(at: 4.0 + zoomIn + 0.02).width < 1.0 - 1e-4, "#128: baked zoom-out still moving when a zoom-in would be done")
    checkApprox(single.cameraRect(at: 4.0 + zoomOut + 0.02).width, 1.0, tolerance: 1e-9, "#128: baked zoom-out done after its duration")

    // Smootherstep + span space: rect matches shotCutRect, midpoint span is the span average,
    // and corners travel in straight lines.
    let cut = 1.0
    for probe in stride(from: 1.0, through: 1.0 + zoomIn, by: 0.05) {
        let baked = single.cameraRect(at: probe)
        let predicted = ZoomCameraTimeline.shotCutRect(at: probe, cutTime: cut, fromCenter: .center, fromZoom: 1.0, toCenter: spot, toZoom: 2.0)
        check(abs(baked.x - predicted.x) < 1e-3 && abs(baked.width - predicted.width) < 1e-3,
              "#128: shotCutRect matches the baked curve at t=\(probe)")
    }
    let mid = ZoomCameraTimeline.shotCutRect(at: cut + zoomIn / 2, cutTime: cut, fromCenter: .center, fromZoom: 1.0, toCenter: spot, toZoom: 2.0)
    checkApprox(mid.width, 0.75, tolerance: 1e-9, "#128: zoom interpolates in span space (midpoint span = average span)")
    let early = ZoomCameraTimeline.shotCutRect(at: cut + zoomIn * 0.1, cutTime: cut, fromCenter: .center, fromZoom: 1.0, toCenter: spot, toZoom: 2.0)
    checkApprox((1.0 - early.width) / (1.0 - 0.5) * 1000, 1000 * (0.1 * 0.1 * 0.1 * (0.1 * (0.1 * 6 - 15) + 10)), tolerance: 1e-6, "#128: quintic smootherstep progress")
    let endRect = CameraRect.clamped(centerX: spot.x, centerY: spot.y, zoom: 2.0)
    let progress = (1.0 - mid.width) / 0.5
    checkApprox(mid.x, endRect.x * progress, tolerance: 1e-9, "#128: left edge moves in a straight line")
    checkApprox(mid.y + mid.height, 1.0 + (endRect.y + endRect.height - 1.0) * progress, tolerance: 1e-9, "#128: bottom edge moves in a straight line")

    // Review fix 1: manual -> adjacent auto hands off straight to the auto shot, no pump out to wide.
    func zoomRange(_ cam: ZoomCameraTimeline, _ from: Double, _ to: Double) -> (min: Double, max: Double, maxStep: Double) {
        var lo = Double.infinity, hi = 0.0, maxStep = 0.0
        var prev = cam.cameraRect(at: from)
        var tt = from
        while tt <= to + 1e-9 {
            let r = cam.cameraRect(at: tt)
            lo = min(lo, r.zoomLevel); hi = max(hi, r.zoomLevel)
            maxStep = max(maxStep, abs(r.x - prev.x), abs(r.y - prev.y), abs(r.width - prev.width))
            prev = r
            tt += 1.0 / 60.0
        }
        return (lo, hi, maxStep)
    }
    let handoffFocus = ZoomFocusPoint(x: 0.4, y: 0.45)
    let handoff = ZoomCameraTimeline(duration: 10.0, videoSize: size, segments: [
        ZoomSegment(startTime: 1.0, endTime: 4.0, zoomLevel: 2.5, focus: handoffFocus, source: .manual),
        ZoomSegment(startTime: 4.0, endTime: 8.0, zoomLevel: 2.0, focus: handoffFocus, source: .click),
    ], cursorSamples: [])
    let handoffRange = zoomRange(handoff, 3.5, 6.0)
    check(handoffRange.min >= 2.0 - 1e-3, "#128: manual 2.5x -> adjacent auto 2.0x never dips below 2.0x (min \(handoffRange.min))")
    checkApprox(handoff.cameraRect(at: 6.0).zoomLevel, 2.0, tolerance: 1e-6, "#128: handoff settles on the auto shot")
    let sameShot = ZoomCameraTimeline(duration: 10.0, videoSize: size, segments: [
        ZoomSegment(startTime: 1.0, endTime: 4.0, zoomLevel: 2.0, focus: handoffFocus, source: .manual),
        ZoomSegment(startTime: 4.0, endTime: 8.0, zoomLevel: 2.0, focus: handoffFocus, source: .click),
    ], cursorSamples: [])
    let sameRange = zoomRange(sameShot, 3.5, 6.0)
    check(sameRange.min >= 2.0 - 1e-3 && sameRange.maxStep < 1e-3, "#128: same pose across manual -> auto handoff does not move (min \(sameRange.min), step \(sameRange.maxStep))")

    // Review fix 2: a manual segment starting mid-release does not jump.
    let backToBack = ZoomCameraTimeline(duration: 8.0, videoSize: size, segments: [
        ZoomSegment(startTime: 1.0, endTime: 3.0, zoomLevel: 3.0, focus: ZoomFocusPoint(x: 0.3, y: 0.3), source: .manual),
        ZoomSegment(startTime: 3.3, endTime: 5.0, zoomLevel: 3.0, focus: ZoomFocusPoint(x: 0.7, y: 0.7), source: .manual),
    ], cursorSamples: [])
    let reentry = zoomRange(backToBack, 3.0, 3.8)
    check(reentry.maxStep < 0.05, "#128: manual segment starting mid-release moves smoothly (max step \(reentry.maxStep))")

    // Review fix 4: auto segments 0.2 s apart pan straight across instead of starting a zoom-out.
    let nearSegments = ZoomCameraTimeline(duration: 8.0, videoSize: size, segments: [
        ZoomSegment(startTime: 1.0, endTime: 3.0, zoomLevel: 2.0, focus: ZoomFocusPoint(x: 0.3, y: 0.3), source: .click),
        ZoomSegment(startTime: 3.2, endTime: 6.0, zoomLevel: 2.0, focus: ZoomFocusPoint(x: 0.7, y: 0.6), source: .click),
    ], cursorSamples: [])
    let nearRange = zoomRange(nearSegments, 2.5, 4.5)
    check(nearRange.min >= 2.0 - 1e-6, "#128: segments 0.2 s apart keep 2.0x across the gap (min \(nearRange.min))")
    // Keyframes 0.2 s apart: the later shot starts on time and settles before a click 0.88 s later.
    let lateKeyframe = ZoomFocusPoint(x: 0.7, y: 0.3)
    let trimmed = ZoomCameraTimeline(duration: 8.0, videoSize: size, segments: [
        ZoomSegment(
            startTime: 3.0, endTime: 6.0, zoomLevel: 2.0, focus: ZoomFocusPoint(x: 0.3, y: 0.6),
            focusKeyframes: [
                ZoomFocusKeyframe(time: 3.8, focus: ZoomFocusPoint(x: 0.5, y: 0.5)),
                ZoomFocusKeyframe(time: 4.0, focus: lateKeyframe),
            ],
            source: .click
        ),
    ], cursorSamples: [])
    let atClick = trimmed.cameraRect(at: 4.88)
    check(atClick == trimmed.cameraRect(at: 4.80) && abs(atClick.center.x - 0.7) < 1e-6,
          "#128: later keyframe shot is settled before the click at 4.88 s (center \(atClick.center))")

    // Review fix 3: Follow recordings end on full frame.
    let datasetDir = recordingFixturesDirectory().deletingLastPathComponent().appending(path: "zoom-dataset", directoryHint: .isDirectory)
    let datasetFiles = (try? FileManager.default.contentsOfDirectory(at: datasetDir, includingPropertiesForKeys: nil)) ?? []
    var endsZoomed: [String] = []
    var datasetCount = 0
    for file in datasetFiles where file.lastPathComponent.hasSuffix(".events.json") {
        let log = try RecordingEventLog.decodeJSON(Data(contentsOf: file))
        datasetCount += 1
        let segments = ZoomPlanner.plan(log: log, config: .forSensitivity(.medium, zoomLevel: 2.5, style: .follow))
        let cam = ZoomCameraTimeline(
            duration: log.video.duration,
            videoSize: CGSize(width: log.video.width, height: log.video.height),
            segments: segments, cursorSamples: log.cursorSamples
        )
        if cam.cameraRect(at: log.video.duration).width < 1.0 - 1e-9 { endsZoomed.append(file.lastPathComponent) }
    }
    check(datasetCount == 10 && endsZoomed.isEmpty, "#128: Follow 2.5x ends on full frame on all \(datasetCount) dataset recordings (zoomed: \(endsZoomed))")

    // (d) Old planner config JSON with the removed keys still decodes (and re-encodes without them).
    let current = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: 1.8, style: .clicks)
    var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(current)) as! [String: Any]
    check(legacy["bigJumpDistance"] == nil && legacy["adaptiveZoomMargin"] == nil, "#128: removed planner keys are no longer encoded")
    legacy["adaptiveZoomMargin"] = 0.14
    legacy["adaptiveZoomWindowSeconds"] = 2.0
    legacy["bigJumpDistance"] = 0.4
    legacy["bigJumpZoomFactor"] = 0.82
    let legacyDecoded = try JSONDecoder().decode(ZoomPlannerConfig.self, from: JSONSerialization.data(withJSONObject: legacy))
    check(legacyDecoded == current, "#128: planner config JSON with removed keys decodes")
}

private func testEditProjectFileAndVersionMigration() throws {
    print("Running testEditProjectFileAndVersionMigration...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-f8c-proj-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let seg = ZoomSegment(
        id: UUID(),
        startTime: 1.2,
        endTime: 4.0,
        zoomLevel: 2.1,
        focus: ZoomFocusPoint(x: 0.32, y: 0.64),
        source: .manual
    )
    let original = RecordingEditProject(
        schemaVersion: RecordingEditProject.currentSchemaVersion,
        updatedAt: Date(timeIntervalSince1970: 1_796_500_000),
        autoZoomEnabled: false,
        segments: [seg],
        trimRange: RecordingTrimRange(startTime: 0.8, endTime: 5.5),
        cursorStyle: RecordingCursorStyle(
            size: .extraLarge,
            showClickHighlight: false,
            hideWhenIdle: false,
            idleHideDelaySeconds: 2.5,
            smoothingEnabled: true
        ),
        frameStyle: RecordingFrameStyle(
            isEnabled: true,
            background: RecordingFrameBackgroundPreset.ocean.background,
            paddingFraction: 0.08,
            cornerRadius: 22.0,
            shadowRadius: 28.0,
            shadowOpacity: 0.4
        ),
        exportCodec: .hevc,
        exportResolution: .p1080,
        gifConfig: RecordingGIFExportConfig(maxWidth: 640, frameRate: 15, loopCount: 0)
    )

    let projectURL = tempDir.appending(path: "Clip.macsnap-edit.json")
    try original.saveAtomically(to: projectURL)
    let loaded = try RecordingEditProject.load(from: projectURL)
    check(loaded == original, "v1 RecordingEditProject round-trips losslessly through JSON file")

    // Legacy v0 migration (missing schemaVersion & optional fields)
    let legacyJSON = """
    {
      "segments": [
        {
          "id": "\(seg.id.uuidString)",
          "startTime": 1.0,
          "endTime": 3.0,
          "zoomLevel": 1.9,
          "focus": { "x": 0.4, "y": 0.5 },
          "source": "click"
        }
      ],
      "trimRange": { "startTime": 0.5, "endTime": 6.0 }
    }
    """
    let migrated = try RecordingEditProject.decodeJSON(Data(legacyJSON.utf8))
    check(migrated.schemaVersion == RecordingEditProject.currentSchemaVersion, "Legacy v0 project migrates to current schema version")
    check(migrated.segments.count == 1 && migrated.segments[0].id == seg.id, "Migrated project preserves segments")
    checkApprox(migrated.trimRange.startTime, 0.5, "Migrated project preserves trim start")
    checkApprox(migrated.trimRange.endTime, 6.0, "Migrated project preserves trim end")
    check(migrated.autoZoomEnabled == true, "Migrated project defaults autoZoomEnabled to true")
    check(migrated.cursorStyle == .default, "Migrated project fills default cursorStyle")
    check(migrated.gifConfig == .default, "Migrated project fills default gifConfig")

    // Pre-Smart-Zoom-2.0 v1 project payload (explicit schemaVersion=1, no focusKeyframes field on segments)
    let v1PreKeyframesJSON = """
    {
      "autoZoomEnabled": true,
      "cursorStyle": {
        "hideWhenIdle": true,
        "idleHideDelaySeconds": 3.0,
        "showClickHighlight": true,
        "size": "large",
        "smoothingEnabled": true
      },
      "exportCodec": "h264",
      "exportResolution": "source",
      "frameStyle": {
        "background": { "solid": { "_0": { "alpha": 1, "blue": 0.14, "green": 0.11, "red": 0.1 } } },
        "cornerRadius": 18,
        "isEnabled": false,
        "paddingFraction": 0.06,
        "shadowOpacity": 0.35,
        "shadowRadius": 24
      },
      "gifConfig": { "frameRate": 12, "loopCount": 0, "maxWidth": 800 },
      "schemaVersion": 1,
      "segments": [
        {
          "endTime": 4.2,
          "focus": { "x": 0.28, "y": 0.35 },
          "id": "11111111-2222-4333-8444-555555555555",
          "source": "click",
          "startTime": 1.1,
          "zoomLevel": 1.8
        },
        {
          "endTime": 9.0,
          "focus": { "x": 0.72, "y": 0.65 },
          "id": "66666666-7777-4888-8999-aaaaaaaaaaaa",
          "source": "typing",
          "startTime": 6.4,
          "zoomLevel": 1.8
        }
      ],
      "trimRange": { "endTime": 12.0, "startTime": 0.0 },
      "updatedAt": "2026-12-01T12:00:00Z"
    }
    """
    let loadedV1 = try RecordingEditProject.decodeJSON(Data(v1PreKeyframesJSON.utf8))
    check(loadedV1.schemaVersion == 1, "Pre-Smart-Zoom-2.0 v1 project loads with schemaVersion 1")
    check(loadedV1.segments.count == 2, "Pre-Smart-Zoom-2.0 v1 project preserves both segments")
    if loadedV1.segments.count == 2 {
        check(loadedV1.segments[0].focusKeyframes.isEmpty, "v1 segment without focusKeyframes defaults to empty keyframes")
        check(loadedV1.segments[1].source == .typing, "v1 typing segment source preserved")
        let v1Camera = ZoomCameraTimeline(
            duration: 12.0,
            videoSize: CGSize(width: 1920, height: 1080),
            segments: loadedV1.segments,
            cursorSamples: []
        )
        check(v1Camera.cameraRect(at: 2.5).zoomLevel > 1.7, "v1 project renders zoomed camera rect cleanly")
    }

    // Real v1 edit project saved by the old build (no focusKeyframes) loads, preserves segments, and round-trips equivalently
    do {
        let oldEditURL = recordingFixturesDirectory().appending(path: "topbar-hover-nav-26s.macsnap-edit.json")
        let loadedOld = try RecordingEditProject.load(from: oldEditURL)
        check(loadedOld.schemaVersion == 1, "Real v1 edit fixture decodes with schemaVersion 1")
        check(loadedOld.segments.count == 9, "Real v1 edit fixture preserves all 9 segments (got \(loadedOld.segments.count))")
        check(loadedOld.segments.allSatisfy { $0.focusKeyframes.isEmpty }, "Real v1 edit fixture segments have empty focusKeyframes")
        let savedURL = tempDir.appending(path: "topbar-roundtrip.macsnap-edit.json")
        try loadedOld.saveAtomically(to: savedURL)
        let reloadedOld = try RecordingEditProject.load(from: savedURL)
        check(reloadedOld == loadedOld, "Real v1 edit fixture saves back equivalently")
    }

    // Lenient decoding of unknown future ZoomSegment.Source values falls back to .click
    do {
        let unknownSourceJSON = """
        {
          "id": "\(seg.id.uuidString)",
          "startTime": 1.0,
          "endTime": 3.0,
          "zoomLevel": 1.8,
          "focus": { "x": 0.4, "y": 0.5 },
          "source": "future_gaze_signal"
        }
        """
        let decodedUnknown = try JSONDecoder().decode(ZoomSegment.self, from: Data(unknownSourceJSON.utf8))
        check(decodedUnknown.source == .click, "Unknown ZoomSegment.source decodes leniently to .click (got \(decodedUnknown.source))")
    }

    // Keyframed segment round-trip and editor manipulation (move, resize drop/carry, relative zoom scaling, focus lock)
    let keyframedSeg = ZoomSegment(
        id: UUID(),
        startTime: 2.0,
        endTime: 8.0,
        zoomLevel: 1.8,
        focus: ZoomFocusPoint(x: 0.3, y: 0.3),
        focusKeyframes: [
            ZoomFocusKeyframe(time: 2.0, focus: ZoomFocusPoint(x: 0.3, y: 0.3)),
            ZoomFocusKeyframe(time: 4.5, focus: ZoomFocusPoint(x: 0.5, y: 0.5), zoomFactor: 0.82, isPanEaseOut: true),
            ZoomFocusKeyframe(time: 6.0, focus: ZoomFocusPoint(x: 0.7, y: 0.7)),
            ZoomFocusKeyframe(time: 7.5, focus: ZoomFocusPoint(x: 0.8, y: 0.8)),
        ],
        source: .dwell
    )
    let kfProject = RecordingEditProject(
        updatedAt: Date(timeIntervalSince1970: 1_796_500_123),
        segments: [keyframedSeg],
        trimRange: .full(duration: 15.0)
    )
    let kfDecoded = try RecordingEditProject.decodeJSON(try kfProject.encodeJSON())
    check(kfDecoded == kfProject, "Keyframed ZoomSegment round-trips losslessly through RecordingEditProject JSON")

    let movedProject = RecordingTimelineEditor.moveSegment(
        id: keyframedSeg.id,
        toStartTime: 4.0,
        in: kfProject,
        totalDuration: 15.0
    )
    if let moved = movedProject.segments.first {
        checkApprox(moved.startTime, 4.0, "Moved keyframed segment starts at 4.0")
        check(moved.focusKeyframes.count == 4, "Moving keyframed segment keeps all keyframes")
        checkApprox(moved.focusKeyframes[1].time, 6.5, "Moving keyframed segment shifts keyframe timestamps by delta")
    }

    // Resizing end from 8.0 -> 5.0 drops later keyframes (6.0, 7.5) instead of stacking them at 5.0
    let resizedEndProject = RecordingTimelineEditor.resizeSegmentEnd(
        id: keyframedSeg.id,
        to: 5.0,
        in: kfProject,
        totalDuration: 15.0
    )
    if let resized = resizedEndProject.segments.first {
        check(resized.focusKeyframes.count == 2, "Resizing segment end drops keyframes past new end (got \(resized.focusKeyframes.count))")
        checkApprox(resized.focusKeyframes.last?.time ?? 0.0, 4.5, "Remaining last keyframe keeps its original timestamp (not stacked at end)")
    }

    // Unsorted focusKeyframes are sorted chronologically in ZoomSegment.init and on JSON decode
    do {
        let unsorted = ZoomSegment(
            startTime: 1.0,
            endTime: 6.0,
            zoomLevel: 1.8,
            focus: ZoomFocusPoint(x: 0.2, y: 0.2),
            focusKeyframes: [
                ZoomFocusKeyframe(time: 4.0, focus: ZoomFocusPoint(x: 0.8, y: 0.8)),
                ZoomFocusKeyframe(time: 1.0, focus: ZoomFocusPoint(x: 0.2, y: 0.2)),
                ZoomFocusKeyframe(time: 2.5, focus: ZoomFocusPoint(x: 0.5, y: 0.5)),
            ],
            source: .click
        )
        check(unsorted.focusKeyframes.map(\.time) == [1.0, 2.5, 4.0],
              "ZoomSegment.init must sort focusKeyframes chronologically")
        check(unsorted.activeKeyframeIndex(at: 3.0) == 1,
              "activeKeyframeIndex must resolve correctly after init sorting")

        let unsortedJSON = """
        {
          "id": "\(unsorted.id.uuidString)",
          "startTime": 1.0,
          "endTime": 6.0,
          "zoomLevel": 1.8,
          "focus": { "x": 0.2, "y": 0.2 },
          "focusKeyframes": [
            { "time": 4.0, "focus": { "x": 0.8, "y": 0.8 } },
            { "time": 1.0, "focus": { "x": 0.2, "y": 0.2 } },
            { "time": 2.5, "focus": { "x": 0.5, "y": 0.5 } }
          ],
          "source": "click"
        }
        """
        let decodedSorted = try JSONDecoder().decode(ZoomSegment.self, from: Data(unsortedJSON.utf8))
        check(decodedSorted.focusKeyframes.map(\.time) == [1.0, 2.5, 4.0],
              "ZoomSegment JSON decode must sort focusKeyframes chronologically")
        check(decodedSorted.activeKeyframeIndex(at: 3.0) == 1,
              "activeKeyframeIndex must resolve correctly after JSON decode")
    }

    // Resizing start from 2.0 -> 5.2 drops 2.0, re-times last-before-start (4.5, isPanEaseOut=true) to 5.2, clears isPanEaseOut, keeps 6.0 & 7.5
    let resizedStartProject = RecordingTimelineEditor.resizeSegmentStart(
        id: keyframedSeg.id,
        to: 5.2,
        in: kfProject,
        totalDuration: 15.0
    )
    if let resizedStart = resizedStartProject.segments.first {
        check(resizedStart.focusKeyframes.count == 3, "Resizing segment start keeps carried start + in-range keyframes (got \(resizedStart.focusKeyframes.count))")
        if resizedStart.focusKeyframes.count == 3 {
            checkApprox(resizedStart.focusKeyframes[0].time, 5.2, "Last keyframe before start is re-timed to new start")
            checkApprox(resizedStart.focusKeyframes[0].focus.x, 0.5, "Carried start keyframe preserves focus of last keyframe before start")
            check(!resizedStart.focusKeyframes[0].isPanEaseOut, "Carried start keyframe clears isPanEaseOut")
            checkApprox(resizedStart.focusKeyframes[1].time, 6.0, "In-range keyframe keeps timestamp")
        }
    }

    // Shrinking start to 6.0 then dragging start back to 3.0 re-times first in-range keyframe to 3.0
    let shrunkStartProject = RecordingTimelineEditor.resizeSegmentStart(
        id: keyframedSeg.id,
        to: 6.0,
        in: kfProject,
        totalDuration: 15.0
    )
    let expandedBackProject = RecordingTimelineEditor.resizeSegmentStart(
        id: keyframedSeg.id,
        to: 3.0,
        in: shrunkStartProject,
        totalDuration: 15.0
    )
    if let expanded = expandedBackProject.segments.first {
        checkApprox(expanded.startTime, 3.0, "Expanded segment starts at 3.0")
        checkApprox(expanded.focusKeyframes.first?.time ?? -1.0, 3.0,
                    "Dragging start earlier after shrinking re-times inRange[0] to segment startTime")
        check(!(expanded.focusKeyframes.first?.isPanEaseOut ?? true),
              "Re-timed inRange[0] clears isPanEaseOut")
    }

    // Raising or lowering segment zoom scales relative keyframe zoomFactor proportionally
    let raisedZoomProject = RecordingTimelineEditor.updateSegmentZoomLevel(
        id: keyframedSeg.id,
        zoomLevel: 2.5,
        in: kfProject
    )
    if let raised = raisedZoomProject.segments.first {
        checkApprox(raised.zoomLevel, 2.5, "Zoom level slider raises keyframed segment zoom")
        checkApprox(raised.targetZoomLevel(at: 4.5), 2.5 * 0.82, tolerance: 1e-4,
                    "Ease-out keyframe scales proportionally when raising segment zoom")
    }
    let loweredZoomProject = RecordingTimelineEditor.updateSegmentZoomLevel(
        id: keyframedSeg.id,
        zoomLevel: 1.3,
        in: kfProject
    )
    if let lowered = loweredZoomProject.segments.first {
        checkApprox(lowered.zoomLevel, 1.3, "Zoom level slider lowers keyframed segment zoom")
        checkApprox(lowered.targetZoomLevel(at: 4.5), max(1.0, 1.3 * 0.82), tolerance: 1e-4,
                    "Ease-out keyframe scales proportionally when lowering segment zoom")
    }

    let manualFocusProject = RecordingTimelineEditor.updateSegmentFocus(
        id: keyframedSeg.id,
        focus: ZoomFocusPoint(x: 0.42, y: 0.58),
        in: kfProject
    )
    if let manualSeg = manualFocusProject.segments.first {
        check(manualSeg.source == .manual, "Setting focus manually switches keyframed segment to .manual")
        check(manualSeg.focusKeyframes.isEmpty, "Setting focus manually clears auto focusKeyframes so focus stays locked")
        checkApprox(manualSeg.focus.x, 0.42, "Manual focus X preserved")
    }

    // Future unsupported version throws explicit error
    let futureJSON = """
    { "schemaVersion": 99, "segments": [] }
    """
    var threwUnsupported = false
    do {
        _ = try RecordingEditProject.decodeJSON(Data(futureJSON.utf8))
    } catch let error as RecordingEditProjectError {
        threwUnsupported = (error == .unsupportedSchemaVersion(99))
    }
    check(threwUnsupported, "Unsupported future schemaVersion throws RecordingEditProjectError.unsupportedSchemaVersion")
}

private func testEditorModelUndoRedoAndPersistence() throws {
    print("Running testEditorModelUndoRedoAndPersistence...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-f8c-undo-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let masterURL = tempDir.appending(path: "UndoDemo.mp4")
    try Data("video".utf8).write(to: masterURL)
    let undoManager = UndoManager()
    undoManager.groupsByEvent = false

    let model = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: true)
    defer { model.tearDown(undoManager: undoManager) }
    model.configureForTesting(duration: 10.0)
    check(model.project.segments.isEmpty, "Fresh testing model starts with 0 segments")

    // 1. Add segment (synchronous undo)
    undoManager.beginUndoGrouping()
    model.seek(to: 2.0)
    let added = model.addSegmentAtPlayhead(undoManager: undoManager)
    undoManager.endUndoGrouping()
    check(added != nil && model.project.segments.count == 1, "Add segment inserts 1 segment")
    check(model.canUndo, "canUndo is true after adding segment")

    guard let segmentID = added?.id else { return }

    // 2. Interactive move coalesced into one undo group
    undoManager.beginUndoGrouping()
    model.beginInteractiveEdit()
    model.previewMoveSegment(id: segmentID, toStartTime: 3.0)
    model.previewMoveSegment(id: segmentID, toStartTime: 4.0)
    model.commitInteractiveEdit(actionName: "Move Zoom Segment", undoManager: undoManager)
    undoManager.endUndoGrouping()
    checkApprox(model.project.segments[0].startTime, 4.0, tolerance: 1e-4, "Move updates segment start to 4.0")

    // 3. Click preview to set focus
    undoManager.beginUndoGrouping()
    let didSetFocus = model.handlePreviewClick(normalizedPoint: ZoomFocusPoint(x: 0.25, y: 0.75), undoManager: undoManager)
    undoManager.endUndoGrouping()
    check(didSetFocus, "Preview click updates selected segment focus")
    checkApprox(model.project.segments[0].focus.x, 0.25, tolerance: 1e-4, "Focus X updated from preview click")
    checkApprox(model.project.segments[0].focus.y, 0.75, tolerance: 1e-4, "Focus Y updated from preview click")

    // 4. Trim & style edit
    undoManager.beginUndoGrouping()
    model.beginInteractiveEdit()
    model.previewTrimStart(1.5)
    model.previewTrimEnd(8.5)
    model.commitInteractiveEdit(actionName: "Trim", undoManager: undoManager)
    undoManager.endUndoGrouping()
    checkApprox(model.project.trimRange.startTime, 1.5, tolerance: 1e-4, "Trim start updated")
    checkApprox(model.project.trimRange.endTime, 8.5, tolerance: 1e-4, "Trim end updated")

    undoManager.beginUndoGrouping()
    model.setFrameStyleEnabled(true, undoManager: undoManager)
    undoManager.endUndoGrouping()
    check(model.project.frameStyle.isEnabled, "Frame style enabled")

    // 5. Undo step by step and verify exact restoration
    model.performUndo(using: undoManager) // undo frame style
    check(!model.project.frameStyle.isEnabled, "Undo restores frameStyle.isEnabled == false")
    check(model.canRedo, "canRedo is true after undo")

    model.performUndo(using: undoManager) // undo trim
    checkApprox(model.project.trimRange.startTime, 0.0, tolerance: 1e-4, "Undo restores trim start")
    checkApprox(model.project.trimRange.endTime, 10.0, tolerance: 1e-4, "Undo restores trim end")

    model.performUndo(using: undoManager) // undo focus
    checkApprox(model.project.segments[0].focus.x, 0.5, tolerance: 1e-4, "Undo restores original focus X")

    model.performUndo(using: undoManager) // undo move
    checkApprox(model.project.segments[0].startTime, 2.0, tolerance: 1e-4, "Undo restores original segment start")

    model.performUndo(using: undoManager) // undo add
    check(model.project.segments.isEmpty, "Undo removes added segment")

    // 6. Redo everything back
    for _ in 0..<5 {
        model.performRedo(using: undoManager)
    }
    check(model.project.segments.count == 1, "Redo restores added segment")
    checkApprox(model.project.segments[0].startTime, 4.0, tolerance: 1e-4, "Redo restores moved segment")
    checkApprox(model.project.segments[0].focus.x, 0.25, tolerance: 1e-4, "Redo restores focus point")
    checkApprox(model.project.trimRange.startTime, 1.5, tolerance: 1e-4, "Redo restores trim")
    check(model.project.frameStyle.isEnabled, "Redo restores frame style")

    // 7. Save & reload from disk
    model.saveProjectNow()
    check(fm.fileExists(atPath: model.projectFileURL.path(percentEncoded: false)), "saveProjectNow writes .macsnap-edit.json")
    let reloaded = try RecordingEditProject.load(from: model.projectFileURL)
    check(reloaded.segments == model.project.segments, "Reloaded project matches edited segments")
    check(reloaded.trimRange == model.project.trimRange, "Reloaded project matches trimRange")
    check(reloaded.frameStyle == model.project.frameStyle, "Reloaded project matches frameStyle")

    // 8. J/K/L shuttle state transitions
    model.shuttleForward()
    checkApprox(Double(model.playbackRate), 1.0, "L once -> 1x")
    model.shuttleForward()
    checkApprox(Double(model.playbackRate), 2.0, "L twice -> 2x")
    model.shuttleForward()
    checkApprox(Double(model.playbackRate), 4.0, "L thrice -> 4x")
    model.pause()
    checkApprox(Double(model.playbackRate), 0.0, "K -> 0x")
    model.seek(to: 5.0)
    model.shuttleBackward()
    checkApprox(Double(model.playbackRate), -1.0, "J once -> -1x")
    model.shuttleBackward()
    checkApprox(Double(model.playbackRate), -2.0, "J twice -> -2x")
    model.pause()
}

private func testEndToEndEditorExportMP4AndGIF(editorScreenshotDir: URL?) async throws {
    print("Running testEndToEndEditorExportMP4AndGIF...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-f8c-e2e-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let width = 960
    let height = 540
    let fps = 30
    let duration = 6.0
    let frameCount = Int(duration) * fps

    let masterURL = tempDir.appending(path: "MacSnap Recording 2026-12-06 at 02.15.00.mp4")
    try await generateSyntheticMP4(
        at: masterURL,
        width: width,
        height: height,
        fps: fps,
        frameCount: frameCount,
        includeAudioTone: true,
        renderWorkspacePattern: true
    )

    // Initial auto-zoom event: single click at t = 0.7s on navy box (bottom-right)
    let log = makeTestLog(
        width: width,
        height: height,
        duration: duration,
        fps: fps,
        cursorSamples: [
            .init(t: 0.0, x: 480, y: 270, inside: true),
            .init(t: 0.7, x: 760, y: 405, inside: true),
            .init(t: 3.0, x: 200, y: 135, inside: true),
            .init(t: 5.5, x: 480, y: 270, inside: true),
        ],
        events: [
            .mouseDown(t: 0.7, x: 760, y: 405, button: .left, clickCount: 1, inside: true),
            .mouseUp(t: 0.8, x: 760, y: 405, button: .left, inside: true),
        ]
    )
    let eventsURL = RecordingFileNaming.eventsSidecarURL(for: masterURL)
    try RecordingEventLogWriter.write(log, to: eventsURL)

    let masterDataBefore = try Data(contentsOf: masterURL)
    let eventsDataBefore = try Data(contentsOf: eventsURL)

    // 1. Load into RecordingEditorModel (verifies AVPlayerItem preview + thumbnails + waveform)
    let editor = RecordingEditorModel(masterVideoURL: masterURL)
    await editor.load()
    check(editor.isLoaded, "RecordingEditorModel loaded synthetic master cleanly")
    check(editor.hasAudioTrack, "RecordingEditorModel detected audio track")
    check(editor.project.segments.count == 1, "RecordingEditorModel auto-planned initial segment")

    let thumbs = await RecordingTimelineThumbnails.generate(for: masterURL, duration: duration, count: 10)
    check(thumbs.count == 10, "Thumbnail strip generated 10 frames (got \(thumbs.count))")
    let waveform = await RecordingAudioWaveformGenerator.generate(for: masterURL, bucketCount: 80)
    check(waveform.count == 80, "Waveform generated 80 buckets (got \(waveform.count))")
    check((waveform.max() ?? 0) > 0.2, "Audio waveform detected 440 Hz tone energy")

    // 2. Apply manual edits via model: delete auto segment, add manual 2.2x segment focused on crimson top-left box,
    //    trim to [1.0, 4.5] (3.5s output), enable Ocean frame style, persist project file.
    let undoManager = UndoManager()
    undoManager.groupsByEvent = false
    if let firstID = editor.project.segments.first?.id {
        editor.deleteSegment(id: firstID, undoManager: undoManager)
    }
    check(editor.project.segments.isEmpty, "Auto segment deleted")

    editor.seek(to: 2.3)
    let manual = editor.addSegmentAtPlayhead(undoManager: undoManager)
    check(manual != nil, "Manual zoom segment added at playhead")
    if let manual {
        editor.setSegmentZoomLevel(2.2, for: manual.id, undoManager: undoManager)
        editor.setSegmentFocus(ZoomFocusPoint(x: 0.20, y: 0.25), for: manual.id, undoManager: undoManager)
    }
    editor.beginInteractiveEdit()
    editor.previewTrimStart(1.0)
    editor.previewTrimEnd(4.5)
    editor.commitInteractiveEdit(actionName: "Trim", undoManager: undoManager)
    editor.setFrameBackground(RecordingFrameBackgroundPreset.ocean.background, undoManager: undoManager)
    editor.saveProjectNow()

    let projectURL = RecordingFileNaming.editProjectSidecarURL(for: masterURL)
    check(fm.fileExists(atPath: projectURL.path(percentEncoded: false)), "Project file <name>.macsnap-edit.json saved next to master")

    // Reopen fresh editor model and confirm edits restored non-destructively
    let reopened = RecordingEditorModel(masterVideoURL: masterURL)
    await reopened.load()
    check(reopened.project.segments.count == 1, "Reopened editor restored 1 edited zoom segment")
    checkApprox(reopened.project.segments[0].zoomLevel, 2.2, tolerance: 1e-4, "Reopened editor restored 2.2x zoom")
    checkApprox(reopened.project.trimRange.startTime, 1.0, tolerance: 1e-4, "Reopened editor restored trim start 1.0s")
    checkApprox(reopened.project.trimRange.endTime, 4.5, tolerance: 1e-4, "Reopened editor restored trim end 4.5s")
    check(reopened.project.frameStyle.isEnabled, "Reopened editor restored frame style")
    reopened.tearDown()

    // 3. Export MP4 honoring edited segments + trim (without frame style first for clean crimson magnification measurement)
    var mp4Config = editor.project.exportConfig()
    mp4Config.frameStyle = .none
    let mp4Result = try await RecordingExporter.export(
        masterVideoURL: masterURL,
        eventLogURL: eventsURL,
        overrideSegments: editor.project.segments,
        trimRange: editor.project.trimRange,
        config: mp4Config
    )
    check(fm.fileExists(atPath: mp4Result.outputURL.path(percentEncoded: false)), "Edited trimmed MP4 export exists")
    let mp4Asset = AVURLAsset(url: mp4Result.outputURL)
    let mp4Duration = try await mp4Asset.load(.duration).seconds
    checkApprox(mp4Duration, 3.5, tolerance: 0.30, "Exported MP4 duration reflects trim [1.0, 4.5] -> ~3.5s")
    let mp4AudioTracks = try await mp4Asset.loadTracks(withMediaType: .audio)
    check(!mp4AudioTracks.isEmpty, "Exported trimmed MP4 preserves audio track")

    // Sample frames in trimmed MP4: t=0.25s (master 1.25s -> unzoomed) vs t=2.1s (master 3.1s -> 2.2x zoom on crimson)
    let mp4Gen = AVAssetImageGenerator(asset: mp4Asset)
    mp4Gen.appliesPreferredTrackTransform = true
    mp4Gen.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
    mp4Gen.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
    let unzoomedFrame = try await mp4Gen.image(at: CMTime(seconds: 0.25, preferredTimescale: 600)).image
    let editedZoomFrame = try await mp4Gen.image(at: CMTime(seconds: 2.1, preferredTimescale: 600)).image
    let unzoomedCrimson = crimsonPixelFraction(in: unzoomedFrame)
    let editedZoomCrimson = crimsonPixelFraction(in: editedZoomFrame)
    print("  F8c trimmed MP4 metrics: unzoomedCrimson=\(String(format: "%.4f", unzoomedCrimson)), editedZoomCrimson=\(String(format: "%.4f", editedZoomCrimson))")
    check(
        editedZoomCrimson > unzoomedCrimson * 2.5,
        "Edited 2.2x manual segment magnifies crimson box in trimmed MP4 (\(editedZoomCrimson) vs \(unzoomedCrimson))"
    )

    // 4. Export Animated GIF honoring edited segments + trim + frame style + max width & fps
    let gifConfig = RecordingGIFExportConfig(maxWidth: 480, frameRate: 10, loopCount: 0)
    let gifProgress = Mutex<[Double]>([])
    let gifResult = try await RecordingGIFExporter.export(
        masterVideoURL: masterURL,
        eventLogURL: eventsURL,
        overrideSegments: editor.project.segments,
        trimRange: editor.project.trimRange,
        renderConfig: editor.project.exportConfig(),
        gifConfig: gifConfig
    ) { p in
        gifProgress.withLock { $0.append(p) }
    }
    check(fm.fileExists(atPath: gifResult.outputURL.path(percentEncoded: false)), "Exported GIF exists")
    check(gifResult.outputURL.pathExtension.lowercased() == "gif", "GIF has .gif extension")
    check(Int(gifResult.outputSize.width) == 480 && Int(gifResult.outputSize.height) == 270, "GIF dimensions match 480x270")
    let gifSource = CGImageSourceCreateWithURL(gifResult.outputURL as CFURL, nil)
    check(gifSource != nil, "ImageIO can open exported GIF")
    if let gifSource {
        let gifType = CGImageSourceGetType(gifSource) as String?
        check(gifType == UTType.gif.identifier, "Exported file UTI is com.compuserve.gif (got \(gifType ?? "nil"))")
        let count = CGImageSourceGetCount(gifSource)
        check(count >= 25 && count <= 42, "Trimmed 3.5s @ 10fps GIF frame count in range 25...42 (got \(count))")
        if let firstFrame = CGImageSourceCreateImageAtIndex(gifSource, 0, nil) {
            check(firstFrame.width == 480 && firstFrame.height == 270, "GIF frame pixel dimensions match 480x270")
        }
        if let fileProps = CGImageSourceCopyProperties(gifSource, nil) as? [CFString: Any],
           let gifDict = fileProps[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
            let loops = gifDict[kCGImagePropertyGIFLoopCount] as? Int ?? -1
            check(loops == 0, "GIF loop count == 0 (infinite)")
        }
    }
    let gifProgValues = gifProgress.withLock { $0 }
    check((gifProgValues.last ?? 0.0) >= 0.99, "GIF export reports completion progress")

    // 5. GIF export cancellation cleanup
    let cancelGIFURL = tempDir.appending(path: "Cancelled.gif")
    let cancelTask = Task { @concurrent in
        try await RecordingGIFExporter.export(
            masterVideoURL: masterURL,
            eventLogURL: eventsURL,
            overrideSegments: editor.project.segments,
            trimRange: .full(duration: duration),
            outputURL: cancelGIFURL,
            renderConfig: editor.project.exportConfig(),
            gifConfig: RecordingGIFExportConfig(maxWidth: 800, frameRate: 20, loopCount: 0)
        )
    }
    try await Task.sleep(for: .milliseconds(40))
    cancelTask.cancel()
    var gifCancelled = false
    do {
        _ = try await cancelTask.value
    } catch RecordingExportError.cancelled {
        gifCancelled = true
    } catch is CancellationError {
        gifCancelled = true
    }
    check(gifCancelled || fm.fileExists(atPath: cancelGIFURL.path(percentEncoded: false)), "GIF cancellation either cancels cleanly or completes fast without throwing unexpected error")
    let leftoverGIFTemps = (try? fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil))?
        .filter { $0.lastPathComponent.hasPrefix(".macsnap-gif-") } ?? []
    check(leftoverGIFTemps.isEmpty, "No leftover temp GIF files remain")

    // 6. Master & event log remain byte-identical
    let masterDataAfter = try Data(contentsOf: masterURL)
    let eventsDataAfter = try Data(contentsOf: eventsURL)
    check(masterDataBefore == masterDataAfter, "Raw master MP4 is byte-identical after F8c edits & exports")
    check(eventsDataBefore == eventsDataAfter, "F8a .events.json is byte-identical after F8c edits & exports")

    // 7. Offscreen PR screenshots in light & dark mode (if requested)
    if let editorScreenshotDir {
        try fm.createDirectory(at: editorScreenshotDir, withIntermediateDirectories: true)
        let framedPreviewGen = AVAssetImageGenerator(asset: AVURLAsset(url: masterURL))
        framedPreviewGen.appliesPreferredTrackTransform = true
        let rawFrame = try await framedPreviewGen.image(at: CMTime(seconds: 3.1, preferredTimescale: 600)).image
        let frameRenderer = RecordingFrameRenderer()
        let previewPlan = RecordingRenderPlan.make(
            eventLog: log,
            overrideSegments: editor.project.segments,
            overrideOutputSize: CGSize(width: 960, height: 540),
            sourceSize: CGSize(width: 960, height: 540),
            duration: duration,
            frameRate: 30,
            config: editor.project.exportConfig()
        )
        let ciRendered = frameRenderer.renderFrame(sourceImage: CIImage(cgImage: rawFrame), at: 3.1, plan: previewPlan)
        let ciCtx = CIContext()
        let previewCGImage = ciCtx.createCGImage(ciRendered, from: CGRect(x: 0, y: 0, width: 960, height: 540))

        // Build clean visual snapshot model with real thumbnails, waveform, 2 segments, trim, and Ocean frame style
        let snapModel = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: false)
        defer { snapModel.tearDown() }
        let seg1 = ZoomSegment(startTime: 1.4, endTime: 3.3, zoomLevel: 2.2, focus: ZoomFocusPoint(x: 0.20, y: 0.25), source: .manual)
        let seg2 = ZoomSegment(startTime: 3.9, endTime: 5.1, zoomLevel: 1.8, focus: ZoomFocusPoint(x: 0.72, y: 0.68), source: .click)
        var snapProject = RecordingEditProject(
            autoZoomEnabled: true,
            segments: [seg1, seg2],
            trimRange: RecordingTrimRange(startTime: 0.8, endTime: 5.3),
            cursorStyle: .default,
            frameStyle: RecordingFrameStyle(
                isEnabled: true,
                background: RecordingFrameBackgroundPreset.ocean.background,
                paddingFraction: 0.06,
                cornerRadius: 18.0,
                shadowRadius: 24.0,
                shadowOpacity: 0.35
            )
        )
        snapProject = snapProject.clamped(to: duration)
        snapModel.configureForTesting(
            duration: duration,
            sourceSize: CGSize(width: 960, height: 540),
            eventLog: log,
            project: snapProject,
            thumbnails: thumbs,
            waveformSamples: waveform
        )
        snapModel.selectSegment(seg1.id)
        snapModel.seek(to: 2.5)

        let workspaceView = RecordingEditorWorkspaceView(model: snapModel, previewSnapshotImage: previewCGImage)
        try renderOffscreenView(
            workspaceView,
            size: CGSize(width: 1120, height: 700),
            appearance: .aqua,
            to: editorScreenshotDir.appending(path: "01-editor-light.png")
        )
        try renderOffscreenView(
            workspaceView,
            size: CGSize(width: 1120, height: 700),
            appearance: .darkAqua,
            to: editorScreenshotDir.appending(path: "02-editor-dark.png")
        )

        snapModel.exportFormat = .gif
        let exportSheetView = RecordingExportSheetView(model: snapModel)
            .background(Color(nsColor: .windowBackgroundColor))
        try renderOffscreenView(
            exportSheetView,
            size: CGSize(width: 460, height: 320),
            appearance: .darkAqua,
            to: editorScreenshotDir.appending(path: "03-export-sheet-gif-dark.png")
        )

        // Variant showing selection on a non-first (middle) segment across a 3-segment zoom track.
        let multiSegModel = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: false)
        defer { multiSegModel.tearDown() }
        let segA = ZoomSegment(startTime: 0.6, endTime: 1.7, zoomLevel: 1.6, focus: ZoomFocusPoint(x: 0.25, y: 0.30), source: .click)
        let segB = ZoomSegment(startTime: 2.2, endTime: 3.6, zoomLevel: 2.2, focus: ZoomFocusPoint(x: 0.56, y: 0.44), source: .manual)
        let segC = ZoomSegment(startTime: 4.1, endTime: 5.2, zoomLevel: 1.8, focus: ZoomFocusPoint(x: 0.78, y: 0.66), source: .typing)
        var multiSegProject = snapProject
        multiSegProject.segments = [segA, segB, segC]
        multiSegProject = multiSegProject.clamped(to: duration)
        multiSegModel.configureForTesting(
            duration: duration,
            sourceSize: CGSize(width: 960, height: 540),
            eventLog: log,
            project: multiSegProject,
            thumbnails: thumbs,
            waveformSamples: waveform
        )
        multiSegModel.selectSegment(segB.id)
        multiSegModel.seek(to: 2.9)

        let multiSegView = RecordingEditorWorkspaceView(model: multiSegModel, previewSnapshotImage: previewCGImage)
        try renderOffscreenView(
            multiSegView,
            size: CGSize(width: 1120, height: 700),
            appearance: .aqua,
            to: editorScreenshotDir.appending(path: "04-editor-selected-second-segment-light.png")
        )
        try renderOffscreenView(
            multiSegView,
            size: CGSize(width: 1120, height: 700),
            appearance: .darkAqua,
            to: editorScreenshotDir.appending(path: "05-editor-selected-second-segment-dark.png")
        )
        print("  Saved 5 editor screenshots to \(editorScreenshotDir.path(percentEncoded: false))")
    }

    editor.tearDown()

    // 8. Library sidecar sync with BOTH .events.json and .macsnap-edit.json
    try? fm.removeItem(at: mp4Result.outputURL)
    try? fm.removeItem(at: gifResult.outputURL)
    try? fm.removeItem(at: cancelGIFURL)

    let scanned = await LibraryScanner.scan(folder: tempDir)
    check(scanned.count == 1, "LibraryScanner ignores .events.json and .macsnap-edit.json (got \(scanned.count))")
    if let item = scanned.first {
        let renamed = try await LibraryFileOperations.rename(item, to: "Edited Clip")
        let renamedEvents = RecordingFileNaming.eventsSidecarURL(for: renamed.url)
        let renamedProject = RecordingFileNaming.editProjectSidecarURL(for: renamed.url)
        check(fm.fileExists(atPath: renamedEvents.path(percentEncoded: false)), "Rename moves .events.json sidecar")
        check(fm.fileExists(atPath: renamedProject.path(percentEncoded: false)), "Rename moves .macsnap-edit.json sidecar")
        check(!fm.fileExists(atPath: projectURL.path(percentEncoded: false)), "Old .macsnap-edit.json removed after rename")

        let (trashed, trashErrors) = await LibraryFileOperations.trash([renamed])
        check(trashErrors.isEmpty && trashed.count == 1, "Trash with both sidecars succeeds")
        check(!fm.fileExists(atPath: renamedProject.path(percentEncoded: false)), ".macsnap-edit.json moved to Trash")

        let (restored, restoreErrors) = await LibraryFileOperations.restore(trashed)
        check(restoreErrors.isEmpty && restored.count == 1, "Restore with both sidecars succeeds")
        check(fm.fileExists(atPath: renamedProject.path(percentEncoded: false)), ".macsnap-edit.json restored from Trash")
    }
}

private func testEditorC1SliderUndoSessionsAndDiscreteEdits() throws {
    print("Running testEditorC1SliderUndoSessionsAndDiscreteEdits...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-c1-sliders-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let masterURL = tempDir.appending(path: "SliderDemo.mp4")
    try Data("video".utf8).write(to: masterURL)

    let undoManager = UndoManager()
    undoManager.groupsByEvent = false
    let model = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: false)
    defer { model.tearDown(undoManager: undoManager) }
    model.configureForTesting(duration: 10.0)

    // Enable frame style so padding/corner/shadow values are exercised
    model.setFrameStyleEnabled(true, undoManager: undoManager)
    let initialPadding = model.project.frameStyle.paddingFraction
    let initialCorner = model.project.frameStyle.cornerRadius
    let initialShadow = model.project.frameStyle.shadowRadius

    // 1. Unchanged preview/discrete values are strict no-ops and never open an interactive session
    model.previewFramePadding(initialPadding)
    model.previewFrameCornerRadius(initialCorner)
    model.previewFrameShadowRadius(initialShadow)
    check(!model.isInteractiveEditActive, "Unchanged previewFrame* does not open an interactive edit session")

    model.setFramePadding(initialPadding, undoManager: undoManager)
    model.setFrameCornerRadius(initialCorner, undoManager: undoManager)
    model.setFrameShadowRadius(initialShadow, undoManager: undoManager)
    model.performUndo(using: undoManager) // Should undo only setFrameStyleEnabled
    check(!model.project.frameStyle.isEnabled, "Unchanged setFrame* created 0 undo steps")
    model.performRedo(using: undoManager)
    check(model.project.frameStyle.isEnabled, "Redo re-enables frame style")

    // 2. Preview call without beginInteractiveEdit does NOT open a dangling session
    model.previewFramePadding(0.10)
    check(!model.isInteractiveEditActive, "previewFramePadding does not implicitly start an interactive edit session")
    model.previewFramePadding(initialPadding) // restore

    // 3. Discrete slider changes (keyboard / VoiceOver path) produce exactly ONE undo step each
    model.setFramePadding(0.10, undoManager: undoManager)
    model.setFrameCornerRadius(24.0, undoManager: undoManager)
    model.setFrameShadowRadius(32.0, undoManager: undoManager)
    check(!model.isInteractiveEditActive, "Discrete slider edits leave no open interactive session")
    checkApprox(model.project.frameStyle.paddingFraction, 0.10, tolerance: 1e-6, "Discrete padding applied")
    checkApprox(model.project.frameStyle.cornerRadius, 24.0, tolerance: 1e-6, "Discrete corner radius applied")
    checkApprox(model.project.frameStyle.shadowRadius, 32.0, tolerance: 1e-6, "Discrete shadow radius applied")

    model.performUndo(using: undoManager)
    checkApprox(model.project.frameStyle.shadowRadius, initialShadow, tolerance: 1e-6, "First undo reverts only shadow radius")
    checkApprox(model.project.frameStyle.cornerRadius, 24.0, tolerance: 1e-6, "First undo keeps corner radius")
    checkApprox(model.project.frameStyle.paddingFraction, 0.10, tolerance: 1e-6, "First undo keeps padding")

    model.performUndo(using: undoManager)
    checkApprox(model.project.frameStyle.cornerRadius, initialCorner, tolerance: 1e-6, "Second undo reverts only corner radius")
    checkApprox(model.project.frameStyle.paddingFraction, 0.10, tolerance: 1e-6, "Second undo keeps padding")

    model.performUndo(using: undoManager)
    checkApprox(model.project.frameStyle.paddingFraction, initialPadding, tolerance: 1e-6, "Third undo reverts only padding")

    // 4. Drag slider (begin -> multiple previews -> commit) produces exactly ONE undo step
    model.beginInteractiveEdit()
    check(model.isInteractiveEditActive, "beginInteractiveEdit opens session")
    model.previewFramePadding(0.08)
    model.previewFramePadding(0.12)
    model.previewFramePadding(0.15)
    model.commitInteractiveEdit(actionName: "Adjust Padding", undoManager: undoManager)
    check(!model.isInteractiveEditActive, "commitInteractiveEdit closes session")
    checkApprox(model.project.frameStyle.paddingFraction, 0.15, tolerance: 1e-6, "Drag committed final padding 0.15")

    // Second drag commits against 0.15, not an older snapshot
    model.beginInteractiveEdit()
    model.previewFramePadding(0.18)
    model.commitInteractiveEdit(actionName: "Adjust Padding", undoManager: undoManager)
    checkApprox(model.project.frameStyle.paddingFraction, 0.18, tolerance: 1e-6, "Second drag committed 0.18")

    model.performUndo(using: undoManager)
    checkApprox(model.project.frameStyle.paddingFraction, 0.15, tolerance: 1e-6, "One undo reverts only the second drag (back to 0.15)")
    model.performUndo(using: undoManager)
    checkApprox(model.project.frameStyle.paddingFraction, initialPadding, tolerance: 1e-6, "Next undo reverts first drag (back to initial)")
}

private func testEditorC2UndoClearingOnSwitchAndC6ExternalUndoObservation() async throws {
    print("Running testEditorC2UndoClearingOnSwitchAndC6ExternalUndoObservation...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-c2-c6-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let clipA = tempDir.appending(path: "Clip A.mp4")
    let clipB = tempDir.appending(path: "Clip B.mp4")
    try Data("a".utf8).write(to: clipA)
    try Data("b".utf8).write(to: clipB)

    let windowUndoManager = UndoManager()
    windowUndoManager.groupsByEvent = false

    // Register an unrelated target action to verify removeAllActions(withTarget:) is scoped to old model
    final class UnrelatedTarget: NSObject {
        var count = 0
    }
    let unrelated = UnrelatedTarget()
    windowUndoManager.beginUndoGrouping()
    windowUndoManager.registerUndo(withTarget: unrelated) { $0.count += 1 }
    windowUndoManager.endUndoGrouping()

    let modelA = RecordingEditorModel(masterVideoURL: clipA, persistsToDisk: false)
    modelA.configureForTesting(duration: 8.0)
    modelA.observeUndoManager(windowUndoManager)

    modelA.setFrameStyleEnabled(true, undoManager: windowUndoManager)
    check(modelA.canUndo, "modelA canUndo after edit")

    // C6: External undo (simulating Edit menu ⌘Z directly on UndoManager) updates modelA.canUndo / canRedo
    windowUndoManager.undo()
    try await Task.sleep(for: .milliseconds(25))
    check(!modelA.project.frameStyle.isEnabled, "External Edit menu undo reverted modelA")
    check(modelA.canRedo, "C6: External undo updates modelA.canRedo == true")

    windowUndoManager.redo()
    try await Task.sleep(for: .milliseconds(25))
    check(modelA.project.frameStyle.isEnabled, "External Edit menu redo reapplied modelA edit")
    check(!modelA.canRedo, "C6: External redo updates modelA.canRedo == false")

    // C2: Switching to Clip B clears all undo actions targeting modelA while preserving unrelated target
    windowUndoManager.removeAllActions(withTarget: modelA)
    modelA.tearDown(undoManager: windowUndoManager)

    let modelB = RecordingEditorModel(masterVideoURL: clipB, persistsToDisk: false)
    defer { modelB.tearDown(undoManager: windowUndoManager) }
    modelB.configureForTesting(duration: 8.0)
    modelB.observeUndoManager(windowUndoManager)

    // Executing undo now should only touch `unrelated`, never `modelA`
    let stateBefore = modelA.project.frameStyle.isEnabled
    windowUndoManager.undo()
    try await Task.sleep(for: .milliseconds(25))
    check(unrelated.count == 1, "Unrelated undo target remained intact")
    check(modelA.project.frameStyle.isEnabled == stateBefore, "C2: Torn-down modelA received no undo action")
    check(!windowUndoManager.canUndo, "C2: No leftover modelA actions remain on window undo stack")
    check(!modelB.canUndo, "C2: modelB synced canUndo == false after switching")
}

private func testEditorC3UnreadableProjectProtectionAndB4Banner() async throws {
    print("Running testEditorC3UnreadableProjectProtectionAndB4Banner...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-c3-b4-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let masterURL = tempDir.appending(path: "Quarterly Walkthrough.mp4")
    try await generateSyntheticMP4(
        at: masterURL,
        width: 640,
        height: 360,
        fps: 30,
        frameCount: 60,
        includeAudioTone: false,
        renderWorkspacePattern: false
    )

    let projectURL = RecordingFileNaming.editProjectSidecarURL(for: masterURL)
    let eventsURL = RecordingFileNaming.eventsSidecarURL(for: masterURL)

    // 1. Corrupt project file + corrupt event log -> editor surfaces both errors and does NOT overwrite project
    let corruptProjectBytes = Data("{ not valid json !!!".utf8)
    try corruptProjectBytes.write(to: projectURL)
    try Data("{ invalid events".utf8).write(to: eventsURL)

    let corruptModel = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: true)
    await corruptModel.load()
    check(corruptModel.isLoaded, "Editor still loads video when project & event log are corrupt")
    check(corruptModel.projectFileErrorMessage != nil, "C3: Corrupt .macsnap-edit.json sets projectFileErrorMessage")
    check(corruptModel.isSavingDisabled, "C3: Corrupt .macsnap-edit.json disables autosave")
    check(corruptModel.eventLogErrorMessage != nil, "B4: Corrupt .events.json surfaces eventLogErrorMessage banner")

    let undoManager = UndoManager()
    undoManager.groupsByEvent = false
    corruptModel.setFrameStyleEnabled(true, undoManager: undoManager)
    corruptModel.setExportCodec(.hevc)
    // Wait past the 350ms autosave debounce and also call saveProjectNow()
    try await Task.sleep(for: .milliseconds(450))
    corruptModel.saveProjectNow()

    let bytesAfterAutosave = try Data(contentsOf: projectURL)
    check(bytesAfterAutosave == corruptProjectBytes, "C3: Corrupt .macsnap-edit.json bytes are unchanged after edits and autosave tick")
    corruptModel.tearDown(undoManager: undoManager)
    check((try Data(contentsOf: projectURL)) == corruptProjectBytes, "C3: tearDown does not overwrite corrupt project file")

    // 2. Future schemaVersion project file + future schemaVersion event log
    let futureProjectBytes = Data("{\"schemaVersion\": 99, \"segments\": []}".utf8)
    try futureProjectBytes.write(to: projectURL)
    try Data("{\"schemaVersion\": 99, \"createdAt\": \"2026-12-06T00:00:00Z\"}".utf8).write(to: eventsURL)

    let futureModel = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: true)
    await futureModel.load()
    check(futureModel.projectFileErrorMessage != nil, "C3: Future schemaVersion project sets projectFileErrorMessage")
    check(futureModel.isSavingDisabled, "C3: Future schemaVersion project disables saving")
    check(futureModel.eventLogErrorMessage != nil, "B4: Future schemaVersion .events.json surfaces eventLogErrorMessage banner")

    futureModel.setFrameStyleEnabled(true, undoManager: undoManager)
    try await Task.sleep(for: .milliseconds(450))
    check((try Data(contentsOf: projectURL)) == futureProjectBytes, "C3: Future schemaVersion project file bytes unchanged after autosave tick")

    // 3. Start Fresh backs up to .bak and resumes saving cleanly
    let backupURL = futureModel.startFreshProject()
    check(backupURL != nil, "C3: startFreshProject returns backup URL")
    if let backupURL {
        check(backupURL.lastPathComponent == "\(projectURL.lastPathComponent).bak", "C3: Backup file named <name>.macsnap-edit.json.bak")
        check((try Data(contentsOf: backupURL)) == futureProjectBytes, "C3: Backup preserves exact unreadable bytes")
    }
    check(!futureModel.isSavingDisabled, "C3: startFreshProject re-enables saving")
    check(futureModel.projectFileErrorMessage == nil, "C3: startFreshProject clears error banner")
    let freshLoaded = try RecordingEditProject.load(from: projectURL)
    check(freshLoaded.frameStyle.isEnabled, "C3: Fresh project file saved with current edits")
    futureModel.tearDown(undoManager: undoManager)
}

private func testEditorC4LibraryRenameTrashAndMinorPersistence() async throws {
    print("Running testEditorC4LibraryRenameTrashAndMinorPersistence...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-c4-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let originalURL = tempDir.appending(path: "Product Overview.mp4")
    let renamedURL = tempDir.appending(path: "Release Overview.mp4")
    try Data("video".utf8).write(to: originalURL)

    var closeRequested = false
    let model = RecordingEditorModel(
        masterVideoURL: originalURL,
        persistsToDisk: true,
        onRequestClose: { closeRequested = true }
    )
    model.configureForTesting(duration: 10.0)

    // Minor: Export setters mark hasUnsavedChanges = true and tearDown flushes within 350ms
    model.setExportCodec(.hevc)
    check(model.hasUnsavedChanges, "Minor: setExportCodec marks hasUnsavedChanges = true")
    model.saveProjectNow()
    check(!model.hasUnsavedChanges, "saveProjectNow clears hasUnsavedChanges")

    model.setExportResolution(.p1080)
    check(model.hasUnsavedChanges, "Minor: setExportResolution marks hasUnsavedChanges = true")
    model.saveProjectNow()

    model.setGIFMaxWidth(640)
    check(model.hasUnsavedChanges, "Minor: setGIFMaxWidth marks hasUnsavedChanges = true")
    model.saveProjectNow()

    model.setGIFFrameRate(15)
    check(model.hasUnsavedChanges, "Minor: setGIFFrameRate marks hasUnsavedChanges = true")

    // Simulate Library rename on disk + notification
    try fm.moveItem(at: originalURL, to: renamedURL)
    let oldProjectURL = RecordingFileNaming.editProjectSidecarURL(for: originalURL)
    let newProjectURL = RecordingFileNaming.editProjectSidecarURL(for: renamedURL)
    if fm.fileExists(atPath: oldProjectURL.path(percentEncoded: false)) {
        try fm.moveItem(at: oldProjectURL, to: newProjectURL)
    }

    NotificationCenter.default.post(
        name: LibraryFileOperations.didRenameCaptureNotification,
        object: nil,
        userInfo: [
            LibraryFileOperations.oldURLUserInfoKey: originalURL,
            LibraryFileOperations.newURLUserInfoKey: renamedURL,
        ]
    )
    try await Task.sleep(for: .milliseconds(30))

    check(model.masterVideoURL.standardizedFileURL == renamedURL.standardizedFileURL, "C4: Rename notification updates masterVideoURL")
    check(model.projectFileURL.standardizedFileURL == newProjectURL.standardizedFileURL, "C4: Rename notification updates projectFileURL")
    check(model.recordingTitle == "Release Overview", "C4: Rename notification updates recordingTitle")

    // Saving after rename writes to NEW project URL and does NOT recreate orphan old project file
    model.saveProjectNow()
    check(!fm.fileExists(atPath: oldProjectURL.path(percentEncoded: false)), "C4: Save after rename does not recreate orphan old .macsnap-edit.json")
    check(fm.fileExists(atPath: newProjectURL.path(percentEncoded: false)), "C4: Save after rename updates renamed .macsnap-edit.json")
    let reloaded = try RecordingEditProject.load(from: newProjectURL)
    check(reloaded.gifConfig.frameRate == 15 && reloaded.exportCodec == .hevc, "Minor + C4: Export settings persisted to renamed project file")

    // Simulate Library trash on disk + notification
    try fm.removeItem(at: renamedURL)
    try? fm.removeItem(at: newProjectURL)
    NotificationCenter.default.post(
        name: LibraryFileOperations.didTrashCapturesNotification,
        object: nil,
        userInfo: [
            LibraryFileOperations.trashedURLsUserInfoKey: [renamedURL.standardizedFileURL],
        ]
    )
    try await Task.sleep(for: .milliseconds(30))

    check(model.wasMasterTrashed, "C4: Trash notification marks wasMasterTrashed")
    check(closeRequested, "C4: Trash notification requests closing editor")
    model.saveProjectNow()
    model.tearDown()
    check(!fm.fileExists(atPath: newProjectURL.path(percentEncoded: false)), "C4: No orphan project file recreated after trash")

    // Direct missing-master guard even without trash notification
    let missingMaster = tempDir.appending(path: "Missing Master.mp4")
    let orphanModel = RecordingEditorModel(masterVideoURL: missingMaster, persistsToDisk: true)
    orphanModel.configureForTesting(duration: 5.0)
    orphanModel.setExportCodec(.hevc)
    orphanModel.saveProjectNow()
    orphanModel.tearDown()
    check(
        !fm.fileExists(atPath: RecordingFileNaming.editProjectSidecarURL(for: missingMaster).path(percentEncoded: false)),
        "C4: Autosave/saveProjectNow refuses to create project file when master video is missing"
    )
}

private func testGIFC5DurationCapDelayAccumulationAndB3B4() async throws {
    print("Running testGIFC5DurationCapDelayAccumulationAndB3B4...")

    // 1. GIF frame delay accumulation across frame rates (GIF89a centisecond grid)
    var acc12 = RecordingGIFExporter.FrameDelayAccumulator(frameRate: 12)
    var sum12 = 0.0
    for _ in 0..<12 {
        let d = acc12.nextDelaySeconds()
        check(d >= 0.08 - 1e-9 && d <= 0.09 + 1e-9, "12 fps frame delay is 0.08 or 0.09 (got \(d))")
        sum12 += d
    }
    checkApprox(sum12, 1.00, tolerance: 1e-6, "12 fps accumulated 12 frames total == 1.00 s exact")
    checkApprox(acc12.totalEmittedSeconds, 1.00, tolerance: 1e-6, "12 fps accumulator tracks totalEmittedSeconds == 1.00 s")

    var acc12Long = RecordingGIFExporter.FrameDelayAccumulator(frameRate: 12)
    for _ in 0..<720 { _ = acc12Long.nextDelaySeconds() }
    checkApprox(acc12Long.totalEmittedSeconds, 60.00, tolerance: 1e-6, "12 fps 720 frames total == 60.00 s exact (no 2.4s drift)")

    var acc15 = RecordingGIFExporter.FrameDelayAccumulator(frameRate: 15)
    for _ in 0..<900 { _ = acc15.nextDelaySeconds() }
    checkApprox(acc15.totalEmittedSeconds, 60.00, tolerance: 1e-6, "15 fps 900 frames total == 60.00 s exact (no 3.0s drift)")

    // 2. Duration cap checks (both maxDurationSeconds = 60s and maxFrameCount/fps)
    let config12 = RecordingGIFExportConfig(maxWidth: 640, frameRate: 12, loopCount: 0)
    checkApprox(config12.effectiveMaxDurationSeconds, 60.0, tolerance: 1e-6, "12 fps effective max duration is 60s")
    check(!config12.exceedsDurationCap(forDuration: 60.0), "60s at 12 fps is within cap")
    check(config12.exceedsDurationCap(forDuration: 61.0), "61s at 12 fps exceeds cap")

    let config20 = RecordingGIFExportConfig(maxWidth: 640, frameRate: 20, loopCount: 0)
    checkApprox(config20.effectiveMaxDurationSeconds, 45.0, tolerance: 1e-6, "20 fps effective max duration is 45s (900 frames / 20 fps)")
    check(config20.exceedsDurationCap(forDuration: 46.0), "46s at 20 fps exceeds cap")

    // Editor model reflects export block state for UI
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-c5-gif-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let capModel = RecordingEditorModel(masterVideoURL: tempDir.appending(path: "LongClip.mp4"), persistsToDisk: false)
    defer { capModel.tearDown() }
    capModel.configureForTesting(duration: 70.0)
    capModel.exportFormat = .gif
    check(capModel.exceedsGIFDurationCap, "C5: Editor flags 70s trimmed clip as exceeding GIF cap")
    check(capModel.isExportBlocked, "C5: Editor blocks GIF export when over cap")
    capModel.exportFormat = .mp4
    check(!capModel.isExportBlocked, "C5: MP4 export is not blocked by GIF cap")

    // 3. Real exporter over-cap refusal on a 50s video @ 20fps (45s cap)
    let longMasterURL = tempDir.appending(path: "LongRecording.mp4")
    try await generateSyntheticMP4(
        at: longMasterURL,
        width: 320,
        height: 180,
        fps: 10,
        frameCount: 470, // 47s
        includeAudioTone: false,
        renderWorkspacePattern: false
    )
    var threwDurationLimit = false
    do {
        _ = try await RecordingGIFExporter.export(
            masterVideoURL: longMasterURL,
            trimRange: RecordingTrimRange(startTime: 0.0, endTime: 47.0),
            gifConfig: config20
        )
    } catch let error as RecordingExportError {
        if case .gifDurationExceedsLimit = error {
            threwDurationLimit = true
        }
    }
    check(threwDurationLimit, "C5: RecordingGIFExporter refuses 47s clip at 20 fps with gifDurationExceedsLimit")

    // 4. Exported GIF reported duration matches actual summed GIF frame delays
    let shortMasterURL = tempDir.appending(path: "ShortClip.mp4")
    try await generateSyntheticMP4(
        at: shortMasterURL,
        width: 320,
        height: 180,
        fps: 30,
        frameCount: 60, // 2.0s
        includeAudioTone: false,
        renderWorkspacePattern: false
    )
    let shortGIF = try await RecordingGIFExporter.export(
        masterVideoURL: shortMasterURL,
        gifConfig: RecordingGIFExportConfig(maxWidth: 320, frameRate: 12, loopCount: 0)
    )
    check(shortGIF.warning == RecordingExporter.missingEventLogWarning, "B4: GIF export with missing event log sets missingEventLogWarning")
    if let source = CGImageSourceCreateWithURL(shortGIF.outputURL as CFURL, nil) {
        let count = CGImageSourceGetCount(source)
        var actualGIFDuration = 0.0
        for index in 0..<count {
            if let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
               let gifDict = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
                let delay = (gifDict[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                    ?? (gifDict[kCGImagePropertyGIFDelayTime] as? Double)
                    ?? 0.0
                actualGIFDuration += delay
            }
        }
        checkApprox(shortGIF.duration, actualGIFDuration, tolerance: 0.02, "C5: Reported GIF duration matches summed actual frame delays")
        checkApprox(actualGIFDuration, 2.0, tolerance: 0.15, "C5 + Minor: 2.0s @ 12fps GIF total playback time stays accurate (~2.0s, got \(actualGIFDuration))")
    }

    // 5. B4: GIF exporter refuses corrupt & future event log unless allowExportWithoutEventLog == true
    let shortEventsURL = RecordingFileNaming.eventsSidecarURL(for: shortMasterURL)
    try Data("{ corrupt".utf8).write(to: shortEventsURL)
    var threwGIFCorrupt = false
    do {
        _ = try await RecordingGIFExporter.export(
            masterVideoURL: shortMasterURL,
            gifConfig: RecordingGIFExportConfig(maxWidth: 320, frameRate: 10, loopCount: 0)
        )
    } catch let error as RecordingExportError {
        if case .eventLogUnreadable = error { threwGIFCorrupt = true }
    }
    check(threwGIFCorrupt, "B4: GIF exporter throws eventLogUnreadable on corrupt .events.json")

    let fallbackGIF = try await RecordingGIFExporter.export(
        masterVideoURL: shortMasterURL,
        gifConfig: RecordingGIFExportConfig(maxWidth: 320, frameRate: 10, loopCount: 0),
        allowExportWithoutEventLog: true
    )
    check(fallbackGIF.warning == RecordingExporter.unreadableEventLogFallbackWarning, "B4: GIF opt-in fallback sets unreadableEventLogFallbackWarning")

    // 6. B3: GIF exporter cleans up hidden temp files on move failure
    let failingMover = RecordingExporter.FileMover { _, _ in
        throw NSError(domain: "TestMove", code: 1, userInfo: [NSLocalizedDescriptionKey: "Simulated move failure"])
    }
    var threwMoveFailure = false
    do {
        _ = try await RecordingGIFExporter.export(
            masterVideoURL: shortMasterURL,
            gifConfig: RecordingGIFExportConfig(maxWidth: 320, frameRate: 10, loopCount: 0),
            allowExportWithoutEventLog: true,
            fileMover: failingMover
        )
    } catch is RecordingExportError {
        threwMoveFailure = true
    }
    check(threwMoveFailure, "B3: GIF exporter throws on move failure")
    let leftoverGIFTemps = (try? fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil))?
        .filter { $0.lastPathComponent.hasPrefix(".macsnap-gif-") } ?? []
    check(leftoverGIFTemps.isEmpty, "B3: No hidden .macsnap-gif-* temp files remain after move failure")
}

private func testWaveformNonContiguousBlockBuffer() throws {
    print("Running testWaveformNonContiguousBlockBuffer...")

    // Build a non-contiguous CMBlockBuffer out of 2 separate memory segments
    let part1: [Float] = [0.25, -0.50, 0.75]
    let part2: [Float] = [-1.0, 0.125, 0.5]

    var composite: CMBlockBuffer?
    let createStatus = CMBlockBufferCreateEmpty(
        allocator: kCFAllocatorDefault,
        capacity: 2,
        flags: 0,
        blockBufferOut: &composite
    )
    check(createStatus == kCMBlockBufferNoErr && composite != nil, "Created empty composite CMBlockBuffer")
    guard let composite else { return }

    for chunk in [part1, part2] {
        let byteCount = chunk.count * MemoryLayout<Float>.stride
        var subBlock: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &subBlock
        )
        check(allocStatus == kCMBlockBufferNoErr && subBlock != nil, "Allocated sub-block")
        if let subBlock {
            chunk.withUnsafeBytes { raw in
                guard let baseAddress = raw.baseAddress else { return }
                _ = CMBlockBufferReplaceDataBytes(
                    with: baseAddress,
                    blockBuffer: subBlock,
                    offsetIntoDestination: 0,
                    dataLength: byteCount
                )
            }
            let appendStatus = CMBlockBufferAppendBufferReference(
                composite,
                targetBBuf: subBlock,
                offsetToData: 0,
                dataLength: byteCount,
                flags: 0
            )
            check(appendStatus == kCMBlockBufferNoErr, "Appended sub-block reference")
        }
    }

    check(!CMBlockBufferIsRangeContiguous(composite, atOffset: 0, length: 0), "Composite CMBlockBuffer is non-contiguous")

    var scratch: [Float] = []
    let count = RecordingAudioWaveformGenerator.copyFloatSamples(from: composite, into: &scratch)
    check(count == 6, "Copied all 6 Float32 samples from non-contiguous CMBlockBuffer (got \(count))")
    let expected = part1 + part2
    for i in 0..<min(count, expected.count) {
        checkApprox(Double(scratch[i]), Double(expected[i]), tolerance: 1e-6, "Non-contiguous sample[\(i)] matches")
    }
}

/// Generates a synthetic variable-frame-rate MP4 with sparse frames and long static gaps,
/// mirroring ScreenCaptureKit's behavior on a mostly static screen.
private func generateSyntheticVFRMP4(
    at url: URL,
    width: Int,
    height: Int,
    frameTimestamps: [Double],
    totalDuration: Double,
    includeAudioTone: Bool = false
) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let videoSettings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: max(2_000_000, width * height * 2),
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
        throw NSError(domain: "SyntheticVFR", code: 1)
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
            throw NSError(domain: "SyntheticVFR", code: 10)
        }
        writer.add(input)
        audioInput = input
    }

    guard writer.startWriting() else {
        throw writer.error ?? NSError(domain: "SyntheticVFR", code: 2)
    }
    writer.startSession(atSourceTime: .zero)

    guard let pool = adaptor.pixelBufferPool else {
        throw NSError(domain: "SyntheticVFR", code: 3)
    }

    let bytesPerRow = width * 4
    var baseBytes = [UInt8](repeating: 0, count: bytesPerRow * height)
    renderMockWorkspaceBackground(into: &baseBytes, width: width, height: height, bytesPerRow: bytesPerRow)

    let sampleRate = 48_000
    let audioSamplesPerChunk = 1024
    let totalAudioSamples = includeAudioTone ? Int(totalDuration * Double(sampleRate)) : 0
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

    var nextVideoIdx = 0
    var nextAudioSample = 0
    var didFinishVideo = false
    var didFinishAudio = audioInput == nil
    let stallClock = ContinuousClock()
    var lastProgress = stallClock.now

    while !didFinishVideo || !didFinishAudio {
        var didWork = false
        if writer.status == .failed {
            throw writer.error ?? NSError(domain: "SyntheticVFR", code: 5, userInfo: [NSLocalizedDescriptionKey: "VFR writer failed"])
        }

        if !didFinishVideo, videoInput.isReadyForMoreMediaData {
            if nextVideoIdx < frameTimestamps.count {
                let timestamp = frameTimestamps[nextVideoIdx]
                autoreleasepool {
                    var pixelBufferOut: CVPixelBuffer?
                    let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOut)
                    if status == kCVReturnSuccess, let pixelBuffer = pixelBufferOut {
                        CVPixelBufferLockBaseAddress(pixelBuffer, [])
                        if let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) {
                            let dstBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
                            let dst = baseAddress.assumingMemoryBound(to: UInt8.self)
                            baseBytes.withUnsafeBytes { srcRaw in
                                guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                                for y in 0..<height {
                                    memcpy(dst.advanced(by: y * dstBytesPerRow), src.advanced(by: y * bytesPerRow), bytesPerRow)
                                }
                            }
                        }
                        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
                        let pts = CMTime(seconds: timestamp, preferredTimescale: 600)
                        _ = adaptor.append(pixelBuffer, withPresentationTime: pts)
                    }
                }
                nextVideoIdx += 1
                didWork = true
            } else {
                videoInput.markAsFinished()
                didFinishVideo = true
                didWork = true
            }
        }

        if !didFinishAudio, let audioInput, audioInput.isReadyForMoreMediaData {
            if nextAudioSample < totalAudioSamples, let audioFormatDesc {
                let chunkCount = min(audioSamplesPerChunk, totalAudioSamples - nextAudioSample)
                var pcm = [Int16](repeating: 0, count: chunkCount * 2)
                for i in 0..<chunkCount {
                    let t = Double(nextAudioSample + i) / Double(sampleRate)
                    let value = Int16(sin(2.0 * .pi * 440.0 * t) * 12_000.0)
                    pcm[i * 2] = value
                    pcm[i * 2 + 1] = value
                }
                let byteCount = pcm.count * MemoryLayout<Int16>.stride
                var blockBuffer: CMBlockBuffer?
                CMBlockBufferCreateWithMemoryBlock(
                    allocator: kCFAllocatorDefault,
                    memoryBlock: nil,
                    blockLength: byteCount,
                    blockAllocator: kCFAllocatorDefault,
                    customBlockSource: nil,
                    offsetToData: 0,
                    dataLength: byteCount,
                    flags: kCMBlockBufferAssureMemoryNowFlag,
                    blockBufferOut: &blockBuffer
                )
                if let blockBuffer {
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
                        presentationTimeStamp: CMTime(value: CMTimeValue(nextAudioSample), timescale: CMTimeScale(sampleRate)),
                        decodeTimeStamp: .invalid
                    )
                    var sampleBuffer: CMSampleBuffer?
                    CMSampleBufferCreateReady(
                        allocator: kCFAllocatorDefault,
                        dataBuffer: blockBuffer,
                        formatDescription: audioFormatDesc,
                        sampleCount: chunkCount,
                        sampleTimingEntryCount: 1,
                        sampleTimingArray: &timing,
                        sampleSizeEntryCount: 0,
                        sampleSizeArray: nil,
                        sampleBufferOut: &sampleBuffer
                    )
                    if let sampleBuffer {
                        _ = audioInput.append(sampleBuffer)
                    }
                }
                nextAudioSample += chunkCount
                didWork = true
            } else {
                audioInput.markAsFinished()
                didFinishAudio = true
                didWork = true
            }
        }

        if didWork {
            lastProgress = stallClock.now
        } else {
            if stallClock.now - lastProgress > .seconds(15) {
                writer.cancelWriting()
                throw NSError(domain: "SyntheticVFR", code: 6, userInfo: [NSLocalizedDescriptionKey:
                    "Synthetic VFR writer stalled for 15 s (video \(nextVideoIdx)/\(frameTimestamps.count), audio \(nextAudioSample)/\(totalAudioSamples)) at \(url.lastPathComponent)"])
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    writer.endSession(atSourceTime: CMTime(seconds: totalDuration, preferredTimescale: 600))
    await writer.finishWriting()
    guard writer.status == .completed else {
        throw writer.error ?? NSError(domain: "SyntheticVFR", code: 4)
    }
}

private func countDecodedVideoFrames(at url: URL) async throws -> Int {
    let asset = AVURLAsset(url: url)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    guard let videoTrack = tracks.first else { return 0 }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
        track: videoTrack,
        outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        ]
    )
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { return 0 }
    reader.add(output)
    guard reader.startReading() else { return 0 }
    var count = 0
    while autoreleasepool(invoking: { output.copyNextSampleBuffer() != nil }) {
        count += 1
    }
    return count
}

private func ffprobeFrameCount(at url: URL) -> Int? {
    let ffprobePath = "/opt/homebrew/bin/ffprobe"
    guard FileManager.default.isExecutableFile(atPath: ffprobePath) else { return nil }
    let process = Process()
    process.executableURL = URL(filePath: ffprobePath)
    process.arguments = [
        "-v", "error",
        "-count_packets",
        "-select_streams", "v:0",
        "-show_entries", "stream=nb_read_packets",
        "-of", "default=nokey=1:noprint_wrappers=1",
        url.path(percentEncoded: false),
    ]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return Int(text)
    } catch {
        return nil
    }
}

private func testVFRStaticScreen60FPSExportAndPreview() async throws {
    print("Running testVFRStaticScreen60FPSExportAndPreview...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-vfr-60fps-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    // 10 s VFR clip with only 14 sparse frames (long static gaps, including 1.5s -> 4.5s with zero source frames)
    let width = 640
    let height = 360
    let duration = 10.0
    let sparseTimestamps: [Double] = [
        0.0, 0.25, 0.75, 1.5,
        4.5, 5.2, 6.0, 6.8,
        7.5, 8.2, 8.9, 9.4, 9.8, 9.95,
    ]
    let masterURL = tempDir.appending(path: "MacSnap Recording 2026-12-06 at 09.00.00.mp4")
    try await generateSyntheticVFRMP4(
        at: masterURL,
        width: width,
        height: height,
        frameTimestamps: sparseTimestamps,
        totalDuration: duration
    )

    let masterFrameCount = try await countDecodedVideoFrames(at: masterURL)
    let masterInfo = try await RecordingVideoCompositionBuilder.loadVideoInfo(for: AVURLAsset(url: masterURL))
    check(masterFrameCount == sparseTimestamps.count, "VFR master has sparse \(sparseTimestamps.count) frames (got \(masterFrameCount))")
    check(masterInfo.frameRate < 20.0, "VFR master nominalFrameRate should be low like ScreenCaptureKit (got \(masterInfo.frameRate))")

    // Click at t=3.0s, the middle of the 3-second static gap (1.5s .. 4.5s). #43 lands the zoom-in
    // one move (~0.6 s) + leadIn before the click, so the whole animation sits inside the gap.
    let clickX = Double(width) * 0.19
    let clickY = Double(height) * 0.21
    var cursorSamples: [RecordingEventLog.CursorSample] = []
    for i in 0...600 {
        let t = Double(i) / 60.0
        cursorSamples.append(.init(t: t, x: clickX, y: clickY, inside: true))
    }
    let events: [RecordingEventLog.InputEvent] = [
        .mouseDown(t: 3.0, x: clickX, y: clickY, button: .left, clickCount: 1, inside: true),
        .mouseUp(t: 3.1, x: clickX, y: clickY, button: .left, inside: true),
    ]
    let log = makeTestLog(
        width: width,
        height: height,
        duration: duration,
        fps: 60,
        cursorSamples: cursorSamples,
        events: events
    )
    let sidecarURL = RecordingFileNaming.eventsSidecarURL(for: masterURL)
    try RecordingEventLogWriter.write(log, to: sidecarURL)

    // 1. Frame rate resolution priority: override > eventLog.targetFrameRate > track > 60
    checkApprox(
        RecordingRenderPlan.resolveFrameRate(eventLog: log, trackFrameRate: masterInfo.frameRate),
        60.0,
        "resolveFrameRate prefers eventLog.video.targetFrameRate (60) over low VFR track nominalFrameRate"
    )
    checkApprox(
        RecordingRenderPlan.resolveFrameRate(overrideFrameRate: 12.0, eventLog: log, trackFrameRate: masterInfo.frameRate),
        12.0,
        "resolveFrameRate respects explicit overrideFrameRate (e.g. GIF 12 fps)"
    )
    checkApprox(
        RecordingRenderPlan.resolveFrameRate(eventLog: nil, trackFrameRate: 24.0),
        24.0,
        "resolveFrameRate falls back to track nominalFrameRate when no event log exists"
    )
    checkApprox(
        RecordingRenderPlan.resolveFrameRate(eventLog: nil, trackFrameRate: 0.0),
        60.0,
        "resolveFrameRate falls back to 60 fps when both event log and track rate are unavailable"
    )

    // 2. Editor preview AVPlayerItem uses 60 fps and kCMPersistentTrackID_Invalid frame timing
    let preview = try await RecordingVideoCompositionBuilder.makePreviewPlayerItem(
        videoURL: masterURL,
        eventLog: log,
        config: .default
    )
    checkApprox(preview.renderPlan.frameRate, 60.0, "Preview renderPlan frameRate must be 60 fps")
    if let previewComp = preview.playerItem.videoComposition {
        check(
            previewComp.frameDuration == CMTime(value: 1, timescale: 60),
            "Preview videoComposition frameDuration must be 1/60s (got \(previewComp.frameDuration))"
        )
        check(
            previewComp.sourceTrackIDForFrameTiming == kCMPersistentTrackID_Invalid,
            "Preview videoComposition must set sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid"
        )
    } else {
        check(false, "Preview AVPlayerItem must attach videoComposition")
    }

    // 3. Editor model load() also resolves 60 fps and invalid sourceTrackIDForFrameTiming
    let editorModel = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: false)
    await editorModel.load()
    check(editorModel.isLoaded, "Editor model loaded VFR recording")
    checkApprox(editorModel.frameRate, 60.0, "Editor model frameRate prefers event log 60 fps over VFR track rate")
    if let editorComp = editorModel.player.currentItem?.videoComposition {
        check(editorComp.frameDuration == CMTime(value: 1, timescale: 60), "Editor player composition runs at 60 fps")
        check(editorComp.sourceTrackIDForFrameTiming == kCMPersistentTrackID_Invalid, "Editor player composition disconnects VFR track timing")
    } else {
        check(false, "Editor model must attach videoComposition")
    }
    editorModel.tearDown()

    // 4. MP4 export of 10 s static VFR clip outputs ~600 frames (60 fps) with smooth zoom inside static gap
    let exportResult = try await RecordingExporter.export(
        masterVideoURL: masterURL,
        eventLogURL: sidecarURL,
        config: .default
    )
    let readerFrames = try await countDecodedVideoFrames(at: exportResult.outputURL)
    let probeFrames = ffprobeFrameCount(at: exportResult.outputURL)
    print("  VFR 10s export metrics: masterFrames=\(masterFrameCount), masterNominalFPS=\(String(format: "%.2f", masterInfo.frameRate)), exportedReaderFrames=\(readerFrames), ffprobeFrames=\(probeFrames.map(String.init) ?? "n/a")")
    check(
        readerFrames >= 580 && readerFrames <= 610,
        "10 s VFR recording must export at 60 fps (~600 frames, got \(readerFrames))"
    )
    if let probeFrames {
        check(
            probeFrames >= 580 && probeFrames <= 610,
            "ffprobe packet count for 10 s VFR export must be ~600 (got \(probeFrames))"
        )
    }

    // Verify smooth zoom animation progresses across intermediate frames inside the 1.5s..4.5s static gap
    let exportedAsset = AVURLAsset(url: exportResult.outputURL)
    let generator = AVAssetImageGenerator(asset: exportedAsset)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 60)
    generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 60)

    let beforeZoom = try await generator.image(at: CMTime(seconds: 2.00, preferredTimescale: 600)).image
    let midZoom = try await generator.image(at: CMTime(seconds: 2.52, preferredTimescale: 600)).image
    let settledZoom = try await generator.image(at: CMTime(seconds: 2.95, preferredTimescale: 600)).image
    let crimsonBefore = crimsonPixelFraction(in: beforeZoom)
    let crimsonMid = crimsonPixelFraction(in: midZoom)
    let crimsonSettled = crimsonPixelFraction(in: settledZoom)
    check(
        crimsonMid > crimsonBefore + 0.005 && crimsonSettled > crimsonMid + 0.01,
        "Zoom must animate smoothly across intermediate frames inside a static VFR gap (before=\(crimsonBefore), mid=\(crimsonMid), settled=\(crimsonSettled))"
    )

    // Verify exported file permissions are 0644
    let attrs = try fm.attributesOfItem(atPath: exportResult.outputURL.path(percentEncoded: false))
    let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
    check((perms & 0o777) == 0o644, "Exported MP4 permissions must be 0644 (got \(String(perms, radix: 8)))")
}

private func testRetinaSourceResolution60FPSAndTrimmedAudioExport() async throws {
    print("Running testRetinaSourceResolution60FPSAndTrimmedAudioExport...")

    // 1. Verify explicit AutoLevel encoder settings and bitrate scaling
    let retinaSize = CGSize(width: 2940, height: 1912)
    let fhdSize = CGSize(width: 1920, height: 1080)
    let h264RetinaSettings = RecordingExporter.videoOutputSettings(codec: .h264, size: retinaSize, frameRate: 60)
    let h264FHDSettings = RecordingExporter.videoOutputSettings(codec: .h264, size: fhdSize, frameRate: 60)
    let hevcRetinaSettings = RecordingExporter.videoOutputSettings(codec: .hevc, size: retinaSize, frameRate: 60)

    let h264Props = h264RetinaSettings[AVVideoCompressionPropertiesKey] as? [String: Any]
    let h264FHDProps = h264FHDSettings[AVVideoCompressionPropertiesKey] as? [String: Any]
    let hevcProps = hevcRetinaSettings[AVVideoCompressionPropertiesKey] as? [String: Any]

    check(
        (h264Props?[AVVideoProfileLevelKey] as? String) == AVVideoProfileLevelH264HighAutoLevel,
        "H.264 export must use AVVideoProfileLevelH264HighAutoLevel"
    )
    check(
        (hevcProps?[AVVideoProfileLevelKey] as? String) == (kVTProfileLevel_HEVC_Main_AutoLevel as String),
        "HEVC export must use kVTProfileLevel_HEVC_Main_AutoLevel"
    )
    check((h264Props?[AVVideoExpectedSourceFrameRateKey] as? Int) == 60, "H.264 sets AVVideoExpectedSourceFrameRateKey = 60")
    check((hevcProps?[AVVideoExpectedSourceFrameRateKey] as? Int) == 60, "HEVC sets AVVideoExpectedSourceFrameRateKey = 60")
    checkApprox(h264Props?[AVVideoMaxKeyFrameIntervalDurationKey] as? Double ?? 0, 2.0, "H.264 keyframe interval is 2s")
    checkApprox(hevcProps?[AVVideoMaxKeyFrameIntervalDurationKey] as? Double ?? 0, 2.0, "HEVC keyframe interval is 2s")

    let h264RetinaBitRate = h264Props?[AVVideoAverageBitRateKey] as? Int ?? 0
    let h264FHDBitRate = h264FHDProps?[AVVideoAverageBitRateKey] as? Int ?? 0
    let hevcRetinaBitRate = hevcProps?[AVVideoAverageBitRateKey] as? Int ?? 0
    check(h264RetinaBitRate > h264FHDBitRate, "Bitrate scales up with Retina pixel count (\(h264RetinaBitRate) > \(h264FHDBitRate))")
    check(hevcRetinaBitRate > 0 && hevcRetinaBitRate < h264RetinaBitRate, "HEVC bitrate is lower than H.264 at same size (\(hevcRetinaBitRate) < \(h264RetinaBitRate))")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-retina-60fps-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    // 2. Generate a 3.0 s Retina (2940x1912) VFR master with stereo AAC audio + 60 fps event log
    let width = 2940
    let height = 1912
    let duration = 3.0
    let masterURL = tempDir.appending(path: "MacSnap Recording 2026-12-06 at 09.30.00.mp4")
    try await generateSyntheticVFRMP4(
        at: masterURL,
        width: width,
        height: height,
        frameTimestamps: [0.0, 0.4, 1.2, 2.1, 2.9],
        totalDuration: duration,
        includeAudioTone: true
    )

    let clickX = Double(width) * 0.25
    let clickY = Double(height) * 0.30
    var cursorSamples: [RecordingEventLog.CursorSample] = []
    for i in 0...180 {
        cursorSamples.append(.init(t: Double(i) / 60.0, x: clickX, y: clickY, inside: true))
    }
    let log = makeTestLog(
        width: width,
        height: height,
        duration: duration,
        fps: 60,
        cursorSamples: cursorSamples,
        events: [
            .mouseDown(t: 1.0, x: clickX, y: clickY, button: .left, clickCount: 1, inside: true),
            .mouseUp(t: 1.1, x: clickX, y: clickY, button: .left, inside: true),
        ]
    )
    let sidecarURL = RecordingFileNaming.eventsSidecarURL(for: masterURL)
    try RecordingEventLogWriter.write(log, to: sidecarURL)

    // 3. Source-resolution 2940x1912 export must keep 60 fps (~180 frames) for both H.264 and HEVC
    for codec in [RecordingExportCodec.h264, RecordingExportCodec.hevc] {
        var config = RecordingExportConfig.default
        config.codec = codec
        config.resolution = .source
        let outURL = tempDir.appending(path: "retina-2940x1912-\(codec.rawValue).mp4")
        let result = try await RecordingExporter.export(
            masterVideoURL: masterURL,
            eventLogURL: sidecarURL,
            outputURL: outURL,
            config: config
        )

        let readerFrames = try await countDecodedVideoFrames(at: result.outputURL)
        let probeFrames = ffprobeFrameCount(at: result.outputURL)
        print("  Retina 2940x1912 \(codec.title) 3s export: readerFrames=\(readerFrames), ffprobeFrames=\(probeFrames.map(String.init) ?? "n/a")")
        check(
            readerFrames >= 174 && readerFrames <= 186,
            "2940x1912 \(codec.title) export must keep 60 fps (~180 frames, got \(readerFrames))"
        )
        if let probeFrames {
            check(
                probeFrames >= 174 && probeFrames <= 186,
                "ffprobe packet count for 2940x1912 \(codec.title) must be ~180 (got \(probeFrames))"
            )
        }

        let exportedAsset = AVURLAsset(url: result.outputURL)
        let info = try await RecordingVideoCompositionBuilder.loadVideoInfo(for: exportedAsset)
        check(Int(info.naturalSize.width) == width && Int(info.naturalSize.height) == height,
              "2940x1912 \(codec.title) output preserves exact source resolution (got \(info.naturalSize))")
        checkApprox(info.duration.seconds, duration, tolerance: 0.15, "2940x1912 \(codec.title) output duration matches 3.0s")

        let audioTracks = try await exportedAsset.loadTracks(withMediaType: .audio)
        check(audioTracks.count == 1, "2940x1912 \(codec.title) export preserves audio track")
        if let audioTrack = audioTracks.first {
            let audioRange = try await audioTrack.load(.timeRange)
            checkApprox(audioRange.duration.seconds, duration, tolerance: 0.2, "2940x1912 \(codec.title) audio duration stays in sync")
        }

        let attrs = try fm.attributesOfItem(atPath: result.outputURL.path(percentEncoded: false))
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        check((perms & 0o777) == 0o644, "2940x1912 \(codec.title) permissions must be 0644")
    }

    // 4. Trimmed 2940x1912 export [0.75, 2.25] -> 1.50 s keeps ~90 frames, exact trimmed duration, and synced audio
    let trimmedURL = tempDir.appending(path: "retina-2940x1912-trimmed.mp4")
    var trimmedConfig = RecordingExportConfig.default
    trimmedConfig.codec = .h264
    trimmedConfig.resolution = .source
    let trimmedResult = try await RecordingExporter.export(
        masterVideoURL: masterURL,
        eventLogURL: sidecarURL,
        trimRange: RecordingTrimRange(startTime: 0.75, endTime: 2.25),
        outputURL: trimmedURL,
        config: trimmedConfig
    )

    let trimmedReaderFrames = try await countDecodedVideoFrames(at: trimmedResult.outputURL)
    let trimmedProbeFrames = ffprobeFrameCount(at: trimmedResult.outputURL)
    print("  Retina 2940x1912 trimmed 1.5s export: readerFrames=\(trimmedReaderFrames), ffprobeFrames=\(trimmedProbeFrames.map(String.init) ?? "n/a")")
    check(
        trimmedReaderFrames >= 84 && trimmedReaderFrames <= 96,
        "Trimmed 1.5s 2940x1912 export must keep 60 fps (~90 frames, got \(trimmedReaderFrames))"
    )
    if let trimmedProbeFrames {
        check(
            trimmedProbeFrames >= 84 && trimmedProbeFrames <= 96,
            "ffprobe packet count for trimmed 1.5s 2940x1912 export must be ~90 (got \(trimmedProbeFrames))"
        )
    }

    let trimmedAsset = AVURLAsset(url: trimmedResult.outputURL)
    let trimmedDuration = try await trimmedAsset.load(.duration).seconds
    checkApprox(trimmedDuration, 1.50, tolerance: 0.15, "Trimmed 2940x1912 export duration matches 1.50s (got \(trimmedDuration))")
    let trimmedAudioTracks = try await trimmedAsset.loadTracks(withMediaType: .audio)
    check(trimmedAudioTracks.count == 1, "Trimmed 2940x1912 export preserves audio track")
    if let trimmedAudio = trimmedAudioTracks.first {
        let range = try await trimmedAudio.load(.timeRange)
        checkApprox(range.start.seconds, 0.0, tolerance: 0.1, "Trimmed audio starts at t=0 (got \(range.start.seconds))")
        checkApprox(range.duration.seconds, 1.50, tolerance: 0.2, "Trimmed audio duration matches 1.50s (got \(range.duration.seconds))")
    }
    let trimmedWaveform = await RecordingAudioWaveformGenerator.generate(for: trimmedResult.outputURL, bucketCount: 24)
    check((trimmedWaveform.max() ?? 0.0) > 0.2, "Trimmed export preserves audible 440 Hz tone energy")

    let trimmedAttrs = try fm.attributesOfItem(atPath: trimmedResult.outputURL.path(percentEncoded: false))
    let trimmedPerms = (trimmedAttrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
    check((trimmedPerms & 0o777) == 0o644, "Trimmed 2940x1912 export permissions must be 0644")
}

private func testRecordingPolishPermissionsHotkeyTempCleanupAndAccessibility() async throws {
    print("Running testRecordingPolishPermissionsHotkeyTempCleanupAndAccessibility...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-polish-test-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    // 1. Master .mp4 permissions normalized from 0600 -> 0644 and Stop Recording hotkey enabled ONLY while recording
    do {
        var hotkeyTransitions: [Bool] = []
        var recordedURL: URL?

        let deps = RecordingCoordinator.Dependencies(
            hasScreenPermission: { true },
            requestScreenPermission: {},
            selectTarget: { mode in makeStubTarget(mode: mode) },
            recordSystemAudio: { false },
            recordMicrophone: { false },
            requestMicrophoneAccess: { false },
            countdownDuration: { .off },
            recordingFrameRate: { .fps60 },
            showCaptureNotification: { false },
            prepareSaveFolder: { tempDir },
            makeSession: { _, outputURL, _, _, _, _ in
                recordedURL = outputURL
                return StubRecordingSession(
                    onStart: {
                        // Simulate SCRecordingOutput creating the master .mp4 with 0600 permissions
                        let payload = Data(repeating: 0xAB, count: 128)
                        try payload.write(to: outputURL)
                        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outputURL.path(percentEncoded: false))
                    },
                    onStop: {
                        RecordingSessionStopResult(
                            timing: .init(
                                firstVideoFramePTS: 100.0,
                                fallbackStartHostTime: 100.0,
                                lastVideoFramePTS: 102.0,
                                recordedDuration: 2.0
                            )
                        )
                    }
                )
            },
            startEventMonitor: { _, _, _ in .init(stop: {}, isKeyTimingEnabled: { false }) },
            postNotification: { _, _ in },
            setStopRecordingHotkeyEnabled: { enabled in
                hotkeyTransitions.append(enabled)
            }
        )

        let coordinator = RecordingCoordinator(dependencies: deps)
        var handlerEvents: [Bool] = []
        coordinator.setStopRecordingHotkeyHandler { handlerEvents.append($0) }
        check(handlerEvents == [false], "Stop hotkey handler starts disabled while idle")

        await coordinator.start(.screen)
        check(coordinator.state.isRecording, "Coordinator entered .recording")
        check(hotkeyTransitions == [true], "Stop hotkey enabled ONLY upon entering .recording (got \(hotkeyTransitions))")
        check(handlerEvents == [false, true], "Stop hotkey handler notified enabled on .recording")

        await coordinator.stop()
        check(coordinator.state == .idle, "Coordinator returned to .idle after stop")
        check(hotkeyTransitions == [true, false], "Stop hotkey disabled immediately on leaving .recording (got \(hotkeyTransitions))")
        check(handlerEvents == [false, true, false], "Stop hotkey handler notified disabled on stop")

        if let recordedURL {
            let attrs = try fm.attributesOfItem(atPath: recordedURL.path(percentEncoded: false))
            let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
            check((perms & 0o777) == 0o644, "Master .mp4 permissions must be normalized from 0600 to 0644 (got \(String(perms, radix: 8)))")
        } else {
            check(false, "Expected recordedURL to be captured")
        }
    }

    // 2. Stale export temp cleanup deletes stale .macsnap-export-*.mp4 and .macsnap-gif-*.gif while protecting fresh/in-use/normal files
    do {
        let cleanupDir = tempDir.appending(path: "cleanup", directoryHint: .isDirectory)
        try fm.createDirectory(at: cleanupDir, withIntermediateDirectories: true)

        let now = Date.now
        let staleDate = now.addingTimeInterval(-10 * 60)
        let freshDate = now.addingTimeInterval(-30)

        let staleMP4 = cleanupDir.appending(path: ".macsnap-export-stale.mp4")
        let staleGIF = cleanupDir.appending(path: ".macsnap-gif-stale.gif")
        let freshMP4 = cleanupDir.appending(path: ".macsnap-export-fresh.mp4")
        let freshGIF = cleanupDir.appending(path: ".macsnap-gif-fresh.gif")
        let activeMP4 = cleanupDir.appending(path: ".macsnap-export-active.mp4")
        let normalMP4 = cleanupDir.appending(path: "MacSnap Recording 2026-12-06 at 09.00.00.mp4")
        let editProject = cleanupDir.appending(path: "MacSnap Recording 2026-12-06 at 09.00.00.macsnap-edit.json")
        let otherDotfile = cleanupDir.appending(path: ".unrelated-hidden.mp4")

        for url in [staleMP4, staleGIF, freshMP4, freshGIF, activeMP4, normalMP4, editProject, otherDotfile] {
            try Data("sample".utf8).write(to: url)
        }
        for url in [staleMP4, staleGIF, activeMP4, normalMP4, editProject, otherDotfile] {
            try fm.setAttributes([.modificationDate: staleDate], ofItemAtPath: url.path(percentEncoded: false))
        }
        for url in [freshMP4, freshGIF] {
            try fm.setAttributes([.modificationDate: freshDate], ofItemAtPath: url.path(percentEncoded: false))
        }

        RecordingExportTempCleanup.registerActiveTempFile(activeMP4)
        defer { RecordingExportTempCleanup.unregisterActiveTempFile(activeMP4) }

        let removed = RecordingExportTempCleanup.removeStaleFiles(in: cleanupDir, now: now)
        let removedNames = Set(removed.map(\.lastPathComponent))
        check(removedNames == [".macsnap-export-stale.mp4", ".macsnap-gif-stale.gif"], "Only stale export temp files removed (got \(removedNames))")
        check(!fm.fileExists(atPath: staleMP4.path(percentEncoded: false)), "Stale .macsnap-export-*.mp4 deleted")
        check(!fm.fileExists(atPath: staleGIF.path(percentEncoded: false)), "Stale .macsnap-gif-*.gif deleted")
        check(fm.fileExists(atPath: freshMP4.path(percentEncoded: false)), "Fresh .macsnap-export-*.mp4 preserved")
        check(fm.fileExists(atPath: freshGIF.path(percentEncoded: false)), "Fresh .macsnap-gif-*.gif preserved")
        check(fm.fileExists(atPath: activeMP4.path(percentEncoded: false)), "Active in-use export temp file preserved")
        check(fm.fileExists(atPath: normalMP4.path(percentEncoded: false)), "Normal recording .mp4 preserved")
        check(fm.fileExists(atPath: editProject.path(percentEncoded: false)), "Edit project .macsnap-edit.json preserved")
        check(fm.fileExists(atPath: otherDotfile.path(percentEncoded: false)), "Unrelated hidden file preserved")

        // After unregistering active file, a second pass cleans it up too
        RecordingExportTempCleanup.unregisterActiveTempFile(activeMP4)
        let removedSecondPass = RecordingExportTempCleanup.removeStaleFiles(in: cleanupDir, now: now)
        check(removedSecondPass.map(\.lastPathComponent) == [".macsnap-export-active.mp4"], "Unregistered stale temp file removed on subsequent cleanup")
    }

    // 3. MenuBarLabel accessibility labels for every RecordingState
    check(MenuBarLabel.accessibilityLabel(for: .idle, formattedElapsedTime: "00:00") == "MacSnap", "Idle accessibility label")
    check(MenuBarLabel.accessibilityLabel(for: .selecting(.area), formattedElapsedTime: "00:00") == "MacSnap", "Selecting accessibility label")
    check(MenuBarLabel.accessibilityLabel(for: .countdown(remaining: 3, mode: .screen), formattedElapsedTime: "00:00") == "Recording starts in 3", "Countdown accessibility label")
    check(MenuBarLabel.accessibilityLabel(for: .starting(.screen), formattedElapsedTime: "00:00") == "Starting recording", "Starting accessibility label")
    check(MenuBarLabel.accessibilityLabel(for: .recording(startedAt: .now, mode: .screen), formattedElapsedTime: "00:05") == "Recording, 00:05", "Recording accessibility label matches 'Recording, 00:05'")
    check(MenuBarLabel.accessibilityLabel(for: .stopping, formattedElapsedTime: "00:05") == "Saving recording", "Stopping accessibility label")
}

private func renderOffscreenView<V: View>(
    _ view: V,
    size: CGSize,
    appearance: NSAppearance.Name,
    to url: URL
) throws {
    let app = NSApplication.shared
    _ = app
    let nsAppearance = NSAppearance(named: appearance)
    let colorScheme: ColorScheme = (appearance == .darkAqua) ? .dark : .light
    let wrapped = view
        .frame(width: size.width, height: size.height)
        .environment(\.colorScheme, colorScheme)

    let hostingView = NSHostingView(rootView: wrapped)
    hostingView.frame = CGRect(origin: .zero, size: size)
    hostingView.appearance = nsAppearance
    hostingView.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date.now.addingTimeInterval(0.05))
    hostingView.layoutSubtreeIfNeeded()

    guard let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) else {
        throw NSError(domain: "OffscreenRender", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not create bitmap rep"])
    }
    nsAppearance?.performAsCurrentDrawingAppearance {
        hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
    }
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "OffscreenRender", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not encode PNG"])
    }
    try pngData.write(to: url, options: .atomic)
}

// MARK: - UI-7 Editor Polish Tests (#50): per-recording zoom style, snapping, old edit files

private func testEditorPolishIssue50(screenshotDir: URL?) throws {
    print("Running testEditorPolishIssue50...")
    let fixturesDir = recordingFixturesDirectory()

    // 1. Old (pre-#50) edit file loads: no per-recording style, follows the global config, saves back without new keys.
    do {
        let oldURL = fixturesDir.appending(path: "topbar-hover-nav-26s.macsnap-edit.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let old = try decoder.decode(RecordingEditProject.self, from: Data(contentsOf: oldURL))
        check(old.zoomStyle == nil && old.zoomSensitivity == nil, "#50: old edit file has no per-recording zoom style")
        check(old.segments.count == 9, "#50: old edit file keeps all 9 segments (got \(old.segments.count))")
        check(old.segments.allSatisfy { !$0.isUserEdited }, "#50: old segments decode with isUserEdited == false")
        let globalClicks = ZoomPlannerConfig.forSensitivity(.high, style: .clicks)
        check(old.plannerConfig(base: globalClicks) == globalClicks, "#50: old file defaults to the global planner config")
        let reencoded = String(decoding: try old.encodeJSON(), as: UTF8.self)
        check(!reencoded.contains("zoomStyle") && !reencoded.contains("isUserEdited"), "#50: unset style / edit flags are not written")

        var styled = old
        styled.zoomStyle = .clicks
        styled.zoomSensitivity = .low
        let roundTrip = try RecordingEditProject.decodeJSON(try styled.encodeJSON())
        check(roundTrip == styled, "#50: per-recording zoom style round-trips")
        let resolved = roundTrip.plannerConfig(base: .default)
        check(resolved.style == .clicks && resolved.sensitivity == .low, "#50: project style + sensitivity override global")
        check(roundTrip.exportConfig(plannerConfig: resolved).plannerConfig.style == .clicks, "#50: export config uses the project style")
    }

    // 2. Snapping math.
    do {
        check(RecordingTimelineEditor.snap(4.97, to: [1.0, 5.0, 9.0], threshold: 0.05) == 5.0, "#50: snap engages inside threshold")
        check(RecordingTimelineEditor.snap(4.90, to: [1.0, 5.0, 9.0], threshold: 0.05) == nil, "#50: no snap outside threshold")
        check(RecordingTimelineEditor.snap(5.02, to: [5.0, 5.05], threshold: 0.1) == 5.0, "#50: snap picks the nearest target")
        check(RecordingTimelineEditor.snap(5.0, to: [5.0], threshold: 0) == nil, "#50: zero threshold never snaps")
        let lead = RecordingTimelineEditor.snapMove(start: 2.03, length: 1.5, to: [2.0, 9.0], threshold: 0.1)
        checkApprox(lead.start, 2.0, "#50: move snaps leading edge")
        check(lead.target == 2.0, "#50: move reports leading target")
        let trail = RecordingTimelineEditor.snapMove(start: 2.46, length: 1.5, to: [4.0], threshold: 0.1)
        checkApprox(trail.start, 2.5, "#50: move snaps trailing edge (end 3.96 → 4.0)")
        let closer = RecordingTimelineEditor.snapMove(start: 1.97, length: 1.0, to: [2.0, 2.92], threshold: 0.1)
        checkApprox(closer.start, 2.0, "#50: move prefers the edge closer to its target")
        let none = RecordingTimelineEditor.snapMove(start: 3.0, length: 1.0, to: [5.5], threshold: 0.1)
        check(none.target == nil && none.start == 3.0, "#50: move without nearby target is unchanged")

        let a = ZoomSegment(startTime: 1.0, endTime: 2.0, zoomLevel: 1.8, focus: .center)
        let b = ZoomSegment(startTime: 4.0, endTime: 6.0, zoomLevel: 1.8, focus: .center)
        let project = RecordingEditProject(segments: [a, b], trimRange: RecordingTrimRange(startTime: 0.5, endTime: 9.0))
        let targets = RecordingTimelineEditor.snapTargets(in: project, playhead: 3.3, totalDuration: 10.0, excludingSegment: b.id)
        check(Set(targets) == [0.0, 10.0, 3.3, 0.5, 9.0, 1.0, 2.0], "#50: snap targets = bounds, playhead, trim, other segment edges (got \(targets))")
    }

    // 3. User edits mark auto segments; no-op moves don't.
    do {
        let seg = ZoomSegment(startTime: 1.0, endTime: 3.0, zoomLevel: 1.8, focus: .center, source: .click)
        let project = RecordingEditProject(segments: [seg], trimRange: .full(duration: 10.0))
        let noop = RecordingTimelineEditor.moveSegment(id: seg.id, toStartTime: 1.0, in: project, totalDuration: 10.0)
        check(noop == project, "#50: no-op move leaves project unchanged")
        let moved = RecordingTimelineEditor.moveSegment(id: seg.id, toStartTime: 2.0, in: project, totalDuration: 10.0)
        check(moved.segments[0].isUserEdited, "#50: move marks the segment user-edited")
        let resized = RecordingTimelineEditor.resizeSegmentEnd(id: seg.id, to: 4.0, in: project, totalDuration: 10.0)
        check(resized.segments[0].isUserEdited, "#50: resize marks the segment user-edited")
        let leveled = RecordingTimelineEditor.updateSegmentZoomLevel(id: seg.id, zoomLevel: 2.4, in: project)
        check(leveled.segments[0].isUserEdited, "#50: zoom level change marks the segment user-edited")
        let roundTrip = try RecordingEditProject.decodeJSON(try leveled.encodeJSON())
        check(roundTrip.segments[0].isUserEdited, "#50: isUserEdited persists")
    }

    // 4. Changing zoom style re-plans auto segments, keeps manual / user-edited ones, and is undoable.
    let logData = try Data(contentsOf: fixturesDir.appending(path: "topbar-hover-nav-26s.events.json"))
    let log = try RecordingEventLog.decodeJSON(logData)
    let duration = log.video.duration
    let sourceSize = CGSize(width: log.video.width, height: log.video.height)
    let masterURL = FileManager.default.temporaryDirectory.appending(path: "macsnap-ui7-\(UUID().uuidString).mp4")

    let undoManager = UndoManager()
    undoManager.groupsByEvent = false
    let model = RecordingEditorModel(masterVideoURL: masterURL, defaultConfig: .default, persistsToDisk: false)
    defer { model.tearDown(undoManager: undoManager) }
    model.configureForTesting(duration: duration, sourceSize: sourceSize, eventLog: log)
    check(model.selectedSegmentID == nil, "#50: editor opens with nothing selected")
    check(model.zoomStyle == .follow, "#50: new project follows the global style (follow)")
    check(model.project.zoomStyle == nil, "#50: new project doesn't pin a style until changed")
    check(!model.project.segments.isEmpty, "#50: follow plan has segments")

    // Manual segment in a gap + one user-edited auto segment.
    model.seek(to: duration - 0.6)
    let manual = model.addSegmentAtPlayhead(undoManager: undoManager)
    check(manual != nil, "#50: manual segment added")
    guard let editedID = model.project.segments.first(where: { $0.source != .manual })?.id else {
        check(false, "#50: need an auto segment to edit")
        return
    }
    model.setSegmentZoomLevel(2.6, for: editedID, undoManager: undoManager)
    let beforeStyle = model.project
    let keptBefore = beforeStyle.segments.filter(\.isKeptOnReplan)
    check(keptBefore.count == 2, "#50: two segments are protected from re-plan (got \(keptBefore.count))")

    model.selectSegment(editedID)
    model.setZoomStyle(.clicks, undoManager: undoManager)
    let afterStyle = model.project
    check(afterStyle.zoomStyle == .clicks, "#50: project stores the new style")
    check(model.effectivePlannerConfig.style == .clicks, "#50: effective planner uses the new style")
    check(afterStyle.segments != beforeStyle.segments, "#50: auto segments were re-planned")
    for kept in keptBefore {
        check(afterStyle.segments.contains(kept), "#50: protected segment \(kept.source) survives re-plan unchanged")
    }
    let freshAuto = afterStyle.segments.filter { !$0.isKeptOnReplan }
    check(!freshAuto.isEmpty, "#50: clicks-only plan contributes auto segments")
    let clicksPlan = RecordingTimelineEditor.sanitizedSegments(
        ZoomPlanner.plan(log: log, config: .forSensitivity(.medium, style: .clicks)),
        totalDuration: duration
    )
    check(freshAuto.allSatisfy { seg in clicksPlan.contains { $0.startTime < seg.endTime && seg.startTime < $0.endTime } },
          "#50: fresh auto segments come from the clicks-only plan (clipped / bridged around protected ones)")
    check(!afterStyle.segments.indices.dropFirst().contains { afterStyle.segments[$0].startTime < afterStyle.segments[$0 - 1].endTime - 1e-9 },
          "#50: re-planned segments don't overlap")
    check(model.renderPlan?.cameraTimeline != nil, "#50: render plan rebuilt for preview")
    check(model.project.exportConfig(plannerConfig: model.effectivePlannerConfig).plannerConfig.style == .clicks,
          "#50: editor export uses the per-recording style")

    model.setZoomSensitivity(.high, undoManager: undoManager)
    check(model.project.zoomSensitivity == .high, "#50: sensitivity stored on the project")
    let afterSensitivity = model.project
    for kept in keptBefore {
        check(afterSensitivity.segments.contains(kept), "#50: protected segment survives sensitivity re-plan")
    }

    undoManager.undo()
    check(model.project == afterStyle, "#50: undo restores the pre-sensitivity project")
    undoManager.undo()
    check(model.project == beforeStyle, "#50: undo restores the follow-style segments and style")
    check(model.zoomStyle == .follow, "#50: undo restores follow style")
    undoManager.redo()
    check(model.project == afterStyle, "#50: redo re-applies the clicks-only plan")

    // 4b. Re-plan bridges short gaps next to kept segments (no pump), never moving kept ones.
    do {
        let panelLog = try RecordingEventLog.decodeJSON(
            try Data(contentsOf: fixturesDir.appending(path: "panel-hover-clicks-29s.events.json"))
        )
        let panelDuration = panelLog.video.duration
        let config = ZoomPlannerConfig.forSensitivity(.medium, style: .clicks)
        let plan = RecordingTimelineEditor.sanitizedSegments(ZoomPlanner.plan(log: panelLog, config: config), totalDuration: panelDuration)
        guard plan.count >= 2, plan[1].startTime - plan[0].endTime > 3.0 else {
            check(false, "#50: panel clicks plan has two sessions with a > 3 s gap")
            return
        }
        // Kept manual segment 1 s after the first session, ending ~1.5 s before the second: both gaps < 3 s.
        let keptStart = plan[0].endTime + 1.0
        let keptEnd = min(plan[1].startTime - 1.5, keptStart + 2.0)
        let keptSegment = ZoomSegment(startTime: keptStart, endTime: keptEnd, zoomLevel: 2.0, focus: .center, source: .manual)
        // Short leftover case: a kept segment ending 0.2 s before the first session ends.
        let tailKept = ZoomSegment(
            startTime: plan[0].endTime - 2.2, endTime: plan[0].endTime - 0.2, zoomLevel: 2.0, focus: .center, source: .manual
        )
        for kept in [[keptSegment], [tailKept, keptSegment]] {
            let project = RecordingEditProject(segments: kept, trimRange: .full(duration: panelDuration))
            let replanned = RecordingTimelineEditor.replanAutoSegments(
                eventLog: panelLog, plannerConfig: config, in: project, totalDuration: panelDuration
            ).segments
            for keptOne in kept {
                check(replanned.contains(keptOne), "#50: kept segment unchanged after bridging re-plan")
            }
            for index in replanned.indices.dropFirst() {
                let gap = replanned[index].startTime - replanned[index - 1].endTime
                let touchesKept = replanned[index].isKeptOnReplan != replanned[index - 1].isKeptOnReplan
                check(gap > -1e-9, "#50: bridged re-plan has no overlaps")
                if touchesKept {
                    check(gap < 1e-9 || gap >= 3.0, "#50: no short gap (pump) next to a kept segment (gap \(gap) at \(replanned[index].startTime))")
                }
            }
        }
    }

    // 5. I / O set trim at playhead (undoable); ← / → step one frame.
    model.seek(to: 2.0)
    model.setTrimInAtPlayhead(undoManager: undoManager)
    checkApprox(model.project.trimRange.startTime, 2.0, tolerance: 1e-6, "#50: I sets trim in at playhead")
    model.seek(to: 12.0)
    model.setTrimOutAtPlayhead(undoManager: undoManager)
    checkApprox(model.project.trimRange.endTime, 12.0, tolerance: 1e-6, "#50: O sets trim out at playhead")
    undoManager.undo()
    checkApprox(model.project.trimRange.endTime, duration, tolerance: 1e-6, "#50: undo restores trim out")
    model.seek(to: 5.0)
    model.step(byFrames: 1)
    checkApprox(model.currentTime, 5.0 + model.frameDuration, tolerance: 1e-9, "#50: → steps one frame")
    model.selectTrim()
    check(model.isTrimSelected && model.selectedSegmentID == nil, "#50: selecting trim clears segment selection")
    model.selectSegment(editedID)
    check(!model.isTrimSelected, "#50: selecting a segment clears trim selection")
    model.clearSelection()
    check(model.selectedSegmentID == nil && !model.isTrimSelected, "#50: Esc clears selection")

    // 6. Offscreen screenshots: nothing selected / segment selected / empty state, light + dark.
    guard let screenshotDir else { return }
    try FileManager.default.createDirectory(at: screenshotDir, withIntermediateDirectories: true)
    let previewURL = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../docs/screenshots/recording-f8b/01-idle-full-frame.png")
    guard let source = CGImageSourceCreateWithURL(previewURL as CFURL, nil),
          let previewImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        check(false, "#50: preview image for screenshots")
        return
    }
    let thumbs = Array(repeating: previewImage, count: 10)
    let waveform: [Float] = (0..<160).map { (index: Int) -> Float in
        let t = Double(index)
        let envelope: Double = 0.6 + 0.4 * abs(cos(t * 0.047))
        let value: Double = 0.25 + 0.55 * abs(sin(t * 0.21)) * envelope
        return Float(value)
    }

    func makeModel(segments: Bool) -> RecordingEditorModel {
        let snap = RecordingEditorModel(masterVideoURL: masterURL, defaultConfig: .default, persistsToDisk: false)
        var project = RecordingEditProject.initial(duration: duration, eventLog: log)
        project.trimRange = RecordingTrimRange(startTime: 1.2, endTime: duration - 2.0)
        if !segments { project.segments = [] }
        snap.configureForTesting(
            duration: duration,
            sourceSize: sourceSize,
            eventLog: log,
            project: project,
            thumbnails: thumbs,
            waveformSamples: waveform
        )
        snap.seek(to: 6.4)
        return snap
    }

    let nothingSelected = makeModel(segments: true)
    let segmentSelected = makeModel(segments: true)
    segmentSelected.selectSegment(segmentSelected.project.segments.dropFirst().first?.id)
    let empty = makeModel(segments: false)
    let shots: [(String, RecordingEditorModel)] = [
        ("nothing-selected", nothingSelected),
        ("segment-selected", segmentSelected),
        ("empty-state", empty),
    ]
    for (name, shotModel) in shots {
        let view = RecordingEditorWorkspaceView(model: shotModel, previewSnapshotImage: previewImage)
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            try renderOffscreenView(
                view,
                size: CGSize(width: 1180, height: 760),
                appearance: appearance,
                to: screenshotDir.appending(path: "\(name)-\(suffix).png")
            )
        }
        shotModel.tearDown()
    }
    try renderOffscreenView(
        RecordingEditorShortcutsView().background(Color(nsColor: .windowBackgroundColor)),
        size: CGSize(width: 420, height: 300),
        appearance: .darkAqua,
        to: screenshotDir.appending(path: "shortcuts-dark.png")
    )
    print("  Saved #50 editor screenshots to \(screenshotDir.path(percentEncoded: false))")
}

// MARK: - Issue #47: pause, restart, discard, recording controls

private func testPauseTimeShiftingIssue47() {
    print("Running testPauseTimeShiftingIssue47...")

    let writer = RecordingEventLogWriter()
    writer.setFallbackStart(hostTime: 100.0)
    writer.recordVideoFrame(ptsSeconds: 100.0)
    let point = RecordingCoordinateMapper.MappedPoint(x: 10, y: 10, insideFrame: true)

    writer.appendMouseDown(hostTime: 101.0, mappedPoint: point, button: .left, clickCount: 1)
    writer.appendCursorSample(hostTime: 101.5, mappedPoint: point)
    // Paused from t1 = 102 to t2 = 105.
    writer.appendMouseDown(hostTime: 103.0, mappedPoint: point, button: .left, clickCount: 1)
    writer.appendKeyDownTiming(hostTime: 104.0)
    writer.appendCursorSample(hostTime: 103.5, mappedPoint: point)
    writer.appendGeometryUpdate(
        hostTime: 104.5,
        sourceRectCG: CGRect(x: 50, y: 50, width: 640, height: 360),
        displayBoundsCG: CGRect(x: 0, y: 0, width: 1440, height: 900),
        scaleFactor: 2.0
    )
    writer.appendMouseDown(hostTime: 106.0, mappedPoint: point, button: .left, clickCount: 1)
    writer.appendCursorSample(hostTime: 106.5, mappedPoint: point)
    writer.recordPause(fromHostTime: 102.0, toHostTime: 105.0)

    checkApprox(writer.totalPausedSeconds, 3.0, "#47: paused duration is t2 - t1")
    check(writer.unpausedHostTime(103.0) == nil, "#47: host time inside a pause has no output time")
    checkApprox(writer.unpausedHostTime(103.0, clampInsidePause: true) ?? -1, 102.0, "#47: clamped pause time maps to the resume point")
    checkApprox(writer.unpausedHostTime(106.0) ?? -1, 103.0, "#47: host time after a pause shifts back by t2 - t1")

    let log = writer.buildLog(
        videoFileName: "paused.mp4",
        source: .init(
            mode: .screen,
            displayID: 1,
            windowID: nil,
            windowTitle: nil,
            applicationName: nil,
            initialGeometry: .init(
                t: 0,
                sourceRect: .init(x: 0, y: 0, width: 640, height: 360),
                displayBounds: .init(x: 0, y: 0, width: 1440, height: 900),
                scaleFactor: 2.0
            )
        ),
        videoWidth: 1280,
        videoHeight: 720,
        targetFrameRate: 60,
        scaleFactor: 2.0,
        audio: .init(systemAudioCaptured: false, microphoneRequested: false, microphoneCaptured: false),
        keyTimingEnabled: true,
        encodedDuration: nil,
        stopHostTime: 108.0
    )

    check(log.events.count == 2, "#47: events inside the pause are dropped (got \(log.events.count))")
    checkApprox(log.events.first?.timestamp ?? -1, 1.0, "#47: event before the pause keeps its time")
    checkApprox(log.events.last?.timestamp ?? -1, 3.0, "#47: event after the pause shifts by t2 - t1 (106 - 100 - 3)")
    check(log.cursorSamples.count == 2, "#47: cursor samples inside the pause are dropped (got \(log.cursorSamples.count))")
    checkApprox(log.cursorSamples.last?.t ?? -1, 3.5, "#47: cursor sample after the pause shifts back")
    check(log.geometryUpdates.count == 2, "#47: geometry change during the pause is kept")
    checkApprox(log.geometryUpdates.last?.t ?? -1, 2.0, "#47: geometry change during the pause applies at the resume point")
    checkApprox(log.video.duration, 5.0, "#47: host-time duration fallback excludes paused time")

    // Encoded duration of the joined file already excludes the pause and is used as is.
    let encodedLog = writer.buildLog(
        videoFileName: "paused.mp4",
        source: log.source,
        videoWidth: 1280,
        videoHeight: 720,
        targetFrameRate: 60,
        scaleFactor: 2.0,
        audio: log.audio,
        keyTimingEnabled: true,
        encodedDuration: 4.9,
        stopHostTime: 108.0
    )
    checkApprox(encodedLog.video.duration, 4.9, "#47: encoded duration of the joined file is not shifted again")
}

private final class PausableStubSession: RecordingSession {
    let outputURL: URL
    var pauseCount = 0
    var resumeCount = 0
    var stopCount = 0
    var discardCount = 0
    var startHostTime: Double?
    var segments: [RecordingTimelineSegment] = []

    init(outputURL: URL) {
        self.outputURL = outputURL
    }

    func start() async throws {
        try Data("frames".utf8).write(to: outputURL)
        startHostTime = RecordingTimelineClock.currentHostTimeSeconds()
    }

    func pause() async throws {
        pauseCount += 1
    }

    func resume() async throws {
        resumeCount += 1
    }

    func stop() async -> RecordingSessionStopResult {
        stopCount += 1
        return RecordingSessionStopResult(timing: .init(
            firstVideoFramePTS: nil,
            fallbackStartHostTime: startHostTime,
            lastVideoFramePTS: nil,
            recordedDuration: nil,
            segments: segments
        ))
    }

    func discard() async {
        discardCount += 1
    }
}

/// Coordinator wired to `PausableStubSession`s with counters for every side effect the tests check.
private final class Issue47Harness {
    var sessions: [PausableStubSession] = []
    var selectTargetCount = 0
    var presentedPostStop: [(URL, RecordingEventLog)] = []
    var notifications: [(String, String)] = []
    var showControlsCount = 0
    var hideControlsCount = 0
    var writer: RecordingEventLogWriter?
    var targetExcludesOwnApp = true
    var showsControls = true
    var countdownEnabled = false
    let coordinator: RecordingCoordinator

    init(folder: URL) {
        weak var weakSelf: Issue47Harness?
        var deps = RecordingCoordinator.Dependencies(
            hasScreenPermission: { true },
            requestScreenPermission: {},
            selectTarget: { mode in
                weakSelf?.selectTargetCount += 1
                var target = makeStubTarget(mode: mode)
                target.excludesOwnApplication = weakSelf?.targetExcludesOwnApp ?? true
                return target
            },
            recordSystemAudio: { false },
            recordMicrophone: { false },
            requestMicrophoneAccess: { false },
            countdownDuration: { (weakSelf?.countdownEnabled ?? false) ? .three : .off },
            recordingFrameRate: { .fps30 },
            showCaptureNotification: { false },
            prepareSaveFolder: { folder },
            makeSession: { _, outputURL, _, _, _, _ in
                let session = PausableStubSession(outputURL: outputURL)
                weakSelf?.sessions.append(session)
                return session
            },
            startEventMonitor: { _, writer, _ in
                weakSelf?.writer = writer
                return .init(stop: {}, isKeyTimingEnabled: { false })
            },
            postNotification: { title, body in weakSelf?.notifications.append((title, body)) }
        )
        deps.presentPostStop = { url, log, _ in weakSelf?.presentedPostStop.append((url, log)) }
        deps.showsRecordingControls = { weakSelf?.showsControls ?? false }
        deps.showControls = { _ in weakSelf?.showControlsCount += 1 }
        deps.hideControls = { weakSelf?.hideControlsCount += 1 }
        coordinator = RecordingCoordinator(dependencies: deps)
        weakSelf = self
    }
}

private func testCoordinatorPauseRestartDiscardIssue47() async throws {
    print("Running testCoordinatorPauseRestartDiscardIssue47...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-issue47-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }
    let point = RecordingCoordinateMapper.MappedPoint(x: 1, y: 1, insideFrame: true)

    // --- record → pause → resume → stop ---
    do {
        let harness = Issue47Harness(folder: tempDir)
        let coordinator = harness.coordinator
        await coordinator.start(.screen)
        check(coordinator.state.isRecording, "#47: start reaches .recording")

        try await Task.sleep(for: .milliseconds(30))
        harness.writer?.appendMouseDown(hostTime: RecordingTimelineClock.currentHostTimeSeconds(), mappedPoint: point, button: .left, clickCount: 1)

        await coordinator.pause()
        check(coordinator.state.isPaused, "#47: pause() moves to .paused")
        check(coordinator.state.acceptsStopHotkey, "#47: stop hotkey stays live while paused")
        check(harness.sessions.first?.pauseCount == 1, "#47: pause() pauses the capture session")
        let elapsedAtPause = coordinator.elapsedSeconds

        try await Task.sleep(for: .milliseconds(150))
        harness.writer?.appendMouseDown(hostTime: RecordingTimelineClock.currentHostTimeSeconds(), mappedPoint: point, button: .left, clickCount: 1)
        await coordinator.pause()
        check(harness.sessions.first?.pauseCount == 1, "#47: pause() while paused is ignored")

        await coordinator.resume()
        check(coordinator.state.isRecording, "#47: resume() returns to .recording")
        check(harness.sessions.first?.resumeCount == 1, "#47: resume() resumes the capture session")
        check(coordinator.elapsedSeconds == elapsedAtPause, "#47: elapsed time does not count paused time")

        try await Task.sleep(for: .milliseconds(30))
        harness.writer?.appendMouseDown(hostTime: RecordingTimelineClock.currentHostTimeSeconds(), mappedPoint: point, button: .left, clickCount: 1)
        await coordinator.stop()

        check(coordinator.state == .idle, "#47: stop after resume returns to .idle")
        check(harness.sessions.first?.stopCount == 1, "#47: stop finalizes the session once")
        check(harness.presentedPostStop.count == 1, "#47: stop after a pause still shows the post-stop card")
        if let log = harness.presentedPostStop.first?.1 {
            check(log.events.count == 2, "#47: click during the pause is dropped from the timeline (got \(log.events.count))")
            if log.events.count == 2 {
                let gap = log.events[1].timestamp - log.events[0].timestamp
                check(gap < 0.12, "#47: no gap in the timeline across the pause (gap \(gap)s, paused ≥ 0.15s)")
            }
            check(log.video.duration < 0.2, "#47: duration excludes paused time (got \(log.video.duration))")
        }
    }

    // --- stop while paused closes the open pause ---
    do {
        let harness = Issue47Harness(folder: tempDir)
        let coordinator = harness.coordinator
        await coordinator.start(.screen)
        await coordinator.pause()
        try await Task.sleep(for: .milliseconds(100))
        await coordinator.stop()
        check(coordinator.state == .idle, "#47: stop while paused returns to .idle")
        check(harness.presentedPostStop.count == 1, "#47: stop while paused shows the post-stop card")
        if let log = harness.presentedPostStop.first?.1 {
            check(log.video.duration < 0.08, "#47: open pause at stop is excluded from duration (got \(log.video.duration))")
        }
    }

    // --- record → restart ---
    do {
        let harness = Issue47Harness(folder: tempDir)
        let coordinator = harness.coordinator
        await coordinator.start(.area)
        let firstURL = harness.sessions.first?.outputURL
        await coordinator.restart()

        check(coordinator.state.isRecording, "#47: restart ends in a new .recording take")
        if case let .recording(_, mode) = coordinator.state {
            check(mode == .area, "#47: restart keeps the source mode")
        }
        check(harness.selectTargetCount == 1, "#47: restart reuses the source without the picker")
        check(harness.sessions.count == 2, "#47: restart starts a second capture session")
        check(harness.sessions.first?.discardCount == 1, "#47: restart discards the first take")
        check(harness.sessions.first?.stopCount == 0, "#47: discarded take is not finalized")
        check(harness.presentedPostStop.isEmpty, "#47: restart shows no post-stop card")
        check(coordinator.activeRecordingURL == harness.sessions.last?.outputURL, "#47: active URL is the new take")
        if let firstURL, firstURL != harness.sessions.last?.outputURL {
            check(!fm.fileExists(atPath: firstURL.path(percentEncoded: false)), "#47: first take's file is deleted")
        }
        await coordinator.stop()
        check(harness.presentedPostStop.count == 1, "#47: stopping the restarted take shows the card once")
    }

    // --- restart runs the countdown again ---
    do {
        let harness = Issue47Harness(folder: tempDir)
        let coordinator = harness.coordinator
        await coordinator.start(.screen)
        harness.countdownEnabled = true
        let restartTask = Task { await coordinator.restart() }
        var sawCountdown = false
        for _ in 0..<2000 {
            if case .countdown = coordinator.state {
                sawCountdown = true
                break
            }
            await Task.yield()
        }
        check(sawCountdown, "#47: restart runs the countdown again")
        check(harness.showControlsCount == 1, "#47: controls stay hidden during the restart countdown")
        await coordinator.stop()
        await restartTask.value
        check(coordinator.state == .idle, "#47: stop during the restart countdown cancels it")
    }

    // --- record → discard deletes files ---
    do {
        let harness = Issue47Harness(folder: tempDir)
        let coordinator = harness.coordinator
        await coordinator.start(.screen)
        await coordinator.pause()
        guard let videoURL = harness.sessions.first?.outputURL else {
            check(false, "#47: discard test needs a session")
            return
        }
        let editSidecar = RecordingFileNaming.allSidecarURLs(for: videoURL).last!
        try Data("{}".utf8).write(to: editSidecar)
        check(fm.fileExists(atPath: videoURL.path(percentEncoded: false)), "#47: take exists before discard")

        await coordinator.discard()

        check(coordinator.state == .idle, "#47: discard returns to .idle")
        check(harness.sessions.first?.discardCount == 1, "#47: discard tears down the session without finalizing")
        check(!fm.fileExists(atPath: videoURL.path(percentEncoded: false)), "#47: discard deletes the video")
        for sidecar in RecordingFileNaming.allSidecarURLs(for: videoURL) {
            check(!fm.fileExists(atPath: sidecar.path(percentEncoded: false)), "#47: discard deletes \(sidecar.lastPathComponent)")
        }
        check(harness.presentedPostStop.isEmpty, "#47: discard shows no post-stop card")
        check(harness.notifications.isEmpty, "#47: discard posts no notification")
        check(coordinator.activeRecordingURL == nil, "#47: discard clears the active URL")
        check(harness.hideControlsCount == harness.showControlsCount, "#47: discard closes the controls")
    }

    // --- hide → show keeps recording ---
    do {
        let harness = Issue47Harness(folder: tempDir)
        let coordinator = harness.coordinator
        await coordinator.start(.screen)
        check(harness.showControlsCount == 1, "#47: controls appear when recording starts")

        coordinator.hideControls()
        check(coordinator.areControlsHidden, "#47: hideControls() marks controls hidden")
        check(harness.hideControlsCount == 1, "#47: hideControls() hides the HUD")
        check(coordinator.state.isRecording, "#47: hiding controls keeps recording")

        coordinator.toggleControls()
        check(!coordinator.areControlsHidden, "#47: toggle brings controls back")
        check(harness.showControlsCount == 2, "#47: showing again presents the HUD")
        check(coordinator.state.isRecording, "#47: showing controls keeps recording")
        check(harness.sessions.count == 1 && harness.sessions[0].stopCount == 0, "#47: hide/show never touches the session")

        coordinator.hideControls()
        await coordinator.stop()
        check(harness.hideControlsCount == 2, "#47: controls already hidden are not hidden twice on stop")

        await coordinator.start(.screen)
        check(!coordinator.areControlsHidden, "#47: next recording shows controls again")
        check(harness.showControlsCount == 3, "#47: next recording presents the HUD")
        await coordinator.stop()
        check(harness.hideControlsCount == 3, "#47: stop closes the controls")
        coordinator.showControls()
        check(harness.showControlsCount == 3, "#47: showControls() while idle does nothing")
    }

    // --- setting off, or a filter that would capture MacSnap: no HUD ---
    do {
        let harness = Issue47Harness(folder: tempDir)
        harness.showsControls = false
        await harness.coordinator.start(.screen)
        harness.coordinator.showControls()
        check(harness.showControlsCount == 0, "#47: no controls when the setting is off")
        await harness.coordinator.stop()

        let unsafe = Issue47Harness(folder: tempDir)
        unsafe.targetExcludesOwnApp = false
        await unsafe.coordinator.start(.screen)
        check(unsafe.showControlsCount == 0, "#47: no controls when the capture filter does not exclude MacSnap")
        check(unsafe.coordinator.state.isRecording, "#47: recording still runs without controls")
        await unsafe.coordinator.stop()
    }

    // --- HUD placement ---
    do {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let size = CGSize(width: 260, height: 40)
        let top = RecordingHUDController.origin(panelSize: size, mode: .screen, sourceRect: visible, visibleFrame: visible, savedOffset: nil)
        checkApprox(top.x, 590, "#47: HUD defaults to top center")
        checkApprox(top.y, 875 - 12 - 40, "#47: HUD sits just below the menu bar")

        let area = CGRect(x: 400, y: 300, width: 600, height: 300)
        let aboveArea = RecordingHUDController.origin(panelSize: size, mode: .area, sourceRect: area, visibleFrame: visible, savedOffset: nil)
        check(aboveArea.y >= area.maxY, "#47: area HUD sits outside (above) the selection")
        let tallArea = CGRect(x: 400, y: 100, width: 600, height: 760)
        let belowArea = RecordingHUDController.origin(panelSize: size, mode: .area, sourceRect: tallArea, visibleFrame: visible, savedOffset: nil)
        check(belowArea.y + size.height <= tallArea.minY, "#47: area HUD falls back below the selection")

        let saved = RecordingHUDController.origin(panelSize: size, mode: .window, sourceRect: visible, visibleFrame: visible, savedOffset: CGPoint(x: 5000, y: -50))
        check(visible.insetBy(dx: 11, dy: 11).contains(CGRect(origin: saved, size: size)), "#47: remembered position is clamped to the visible frame")
    }
}

private func testJoinPausedSegmentsIssue47() async throws {
    print("Running testJoinPausedSegmentsIssue47...")
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appending(path: "macsnap-join-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    let first = dir.appending(path: "Recording.mp4")
    let second = dir.appending(path: "segment-1.mp4")
    let empty = dir.appending(path: "segment-2.mp4")
    try await generateSyntheticMP4(at: first, width: 320, height: 180, fps: 30, frameCount: 30)
    try await generateSyntheticMP4(at: second, width: 320, height: 180, fps: 30, frameCount: 45)
    try Data().write(to: empty)

    let placements = try await ScreenRecordingSession.joinSegments([first, second, empty], into: first)
    check(placements.count == 3 && placements[0] != nil && placements[1] != nil && placements[2] == nil,
          "#47: joinSegments returns placements matching non-empty and empty inputs")

    let asset = AVURLAsset(url: first)
    let duration = try await asset.load(.duration).seconds
    checkApprox(duration, 2.5, tolerance: 0.1, "#47: joined file plays both segments back to back")
    let videoTracks = try await asset.loadTracks(withMediaType: .video)
    check(videoTracks.count == 1, "#47: joined file keeps a single video track")
    let leftovers = try fm.contentsOfDirectory(atPath: dir.path(percentEncoded: false)).filter { $0.contains("joining") }
    check(leftovers.isEmpty, "#47: no temporary join file is left behind")
}

private func testPausedSegmentTimelineIssue47Review() async throws {
    print("Running testPausedSegmentTimelineIssue47Review...")
    let point = RecordingCoordinateMapper.MappedPoint(x: 10, y: 10, insideFrame: true)

    // Static tail: segment 0's last frame is at 101.8 but Pause was clicked at 102. The joined file butts
    // segment 1 (first frame 105) right after 1.8 s of video, so the wall-clock pause span (3 s) is wrong.
    let writer = RecordingEventLogWriter()
    writer.setFallbackStart(hostTime: 100.0)
    writer.recordVideoFrame(ptsSeconds: 100.0)
    writer.recordPause(fromHostTime: 102.0, toHostTime: 105.0)
    writer.setSegments([
        RecordingTimelineSegment(startHostTime: 100.0, fileOffset: 0.0, duration: 1.8),
        RecordingTimelineSegment(startHostTime: 105.0, fileOffset: 1.8, duration: nil),
    ])
    checkApprox(writer.segmentVideoTime(forHostTime: 101.0) ?? -1, 1.0, "#47 review: time inside segment 0 is unchanged")
    check(writer.segmentVideoTime(forHostTime: 101.9) == nil, "#47 review: time after segment 0's last frame is not in the file")
    checkApprox(writer.segmentVideoTime(forHostTime: 101.9, clampBetweenSegments: true) ?? -1, 1.8, "#47 review: clamped gap time maps to the join point")
    checkApprox(writer.segmentVideoTime(forHostTime: 106.0) ?? -1, 2.8, "#47 review: time after resume is offset by segment 0's encoded length")

    writer.appendMouseDown(hostTime: 101.0, mappedPoint: point, button: .left, clickCount: 1)
    writer.appendMouseDown(hostTime: 101.9, mappedPoint: point, button: .left, clickCount: 1)
    writer.appendMouseDown(hostTime: 106.0, mappedPoint: point, button: .left, clickCount: 1)
    writer.appendGeometryUpdate(
        hostTime: 104.0,
        sourceRectCG: CGRect(x: 50, y: 50, width: 640, height: 360),
        displayBoundsCG: CGRect(x: 0, y: 0, width: 1440, height: 900),
        scaleFactor: 2.0
    )
    let log = writer.buildLog(
        videoFileName: "paused.mp4",
        source: .init(
            mode: .screen, displayID: 1, windowID: nil, windowTitle: nil, applicationName: nil,
            initialGeometry: .init(
                t: 0,
                sourceRect: .init(x: 0, y: 0, width: 640, height: 360),
                displayBounds: .init(x: 0, y: 0, width: 1440, height: 900),
                scaleFactor: 2.0
            )
        ),
        videoWidth: 1280, videoHeight: 720, targetFrameRate: 60, scaleFactor: 2.0,
        audio: .init(systemAudioCaptured: false, microphoneRequested: false, microphoneCaptured: false),
        keyTimingEnabled: false,
        encodedDuration: nil,
        stopHostTime: 108.0
    )
    let clicks = log.events.map(\.timestamp)
    check(clicks.count == 2, "#47 review: click between segments is dropped (got \(clicks.count))")
    if clicks.count == 2 {
        checkApprox(clicks[0], 1.0, "#47 review: click before the pause keeps its time")
        checkApprox(clicks[1], 2.8, "#47 review: click after resume lines up with the joined timeline")
    }
    let geometry = log.geometryUpdates.map(\.t)
    check(geometry.count == 2 && abs((geometry.last ?? -1) - 1.8) < 0.001, "#47 review: geometry change between segments clamps to the join point")
    checkApprox(log.video.duration, 4.8, "#47 review: duration without an encoded length follows the segments")

    // Segment table built from the bridge's first-frame times and the join's placements.
    let built = ScreenRecordingSession.timelineSegments(
        startHostTimes: [100, nil, 105, 109],
        placements: [
            JoinedSegmentPlacement(videoStart: 0.0, videoDuration: 1.8),
            nil,
            JoinedSegmentPlacement(videoStart: 1.8, videoDuration: 2.0),
            nil,
        ],
        endedPaused: false
    )
    check(built == [
        RecordingTimelineSegment(startHostTime: 100, fileOffset: 0.0, duration: 1.8),
        RecordingTimelineSegment(startHostTime: 105, fileOffset: 1.8, duration: 2.0),
    ], "#47 review: frameless trailing segment leaves previous kept segment closed (got \(built))")

    let builtLiveTail = ScreenRecordingSession.timelineSegments(
        startHostTimes: [100, nil, 105],
        placements: [
            JoinedSegmentPlacement(videoStart: 0.0, videoDuration: 1.8),
            nil,
            JoinedSegmentPlacement(videoStart: 1.8, videoDuration: 2.0),
        ],
        endedPaused: false
    )
    check(builtLiveTail == [
        RecordingTimelineSegment(startHostTime: 100, fileOffset: 0.0, duration: 1.8),
        RecordingTimelineSegment(startHostTime: 105, fileOffset: 1.8, duration: nil),
    ], "#47 review: live final segment is open-ended (got \(builtLiveTail))")

    // Resume on a static screen: no frame for longer than the old 5 s start timeout. Nothing waits for one;
    // the segment simply has no start until its first real frame arrives.
    let unexpectedFailures = Mutex<Int>(0)
    let bridge = ScreenRecordingSessionBridge(onUnexpectedFailure: { _ in unexpectedFailures.withLock { $0 += 1 } })
    bridge.handleRecordingDidStart()
    bridge.handleVideoFrame(ptsSeconds: 100.0)
    bridge.handleVideoFrame(ptsSeconds: 101.8)
    check(bridge.currentSegmentIsLive, "#47 review: first segment is live")
    bridge.prepareForNextSegment(addedAtHostTime: 105.0)
    check(!bridge.currentSegmentIsLive, "#47 review: resumed segment is not live before start/frame")
    bridge.handleVideoFrame(ptsSeconds: 104.9)
    check(bridge.laterSegmentFirstFramePTS == [nil], "#47 review: a frame from before resume does not start the segment")
    bridge.handleVideoFrame(ptsSeconds: 111.2)
    bridge.handleVideoFrame(ptsSeconds: 111.4)
    check(bridge.laterSegmentFirstFramePTS == [111.2], "#47 review: the segment starts at its first real frame, 6 s after resume")
    check(bridge.currentSegmentIsLive, "#47 review: resumed segment becomes live once its first frame arrives")
    check(bridge.currentTiming(recordedDuration: nil).firstVideoFramePTS == 100.0, "#47 review: take start is unchanged")
    check(unexpectedFailures.withLock { $0 } == 0, "#47 review: a frameless resume is not a failure")

    // Coordinator: the session's segment table overrides the wall-clock pause, and a resume that gets
    // no frames keeps the take going until Stop.
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-issue47r-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }
    let harness = Issue47Harness(folder: tempDir)
    let coordinator = harness.coordinator
    await coordinator.start(.screen)
    guard let session = harness.sessions.first, let start = session.startHostTime else {
        check(false, "#47 review: coordinator test needs a started session")
        return
    }
    await coordinator.pause()
    try await Task.sleep(for: .milliseconds(40))
    await coordinator.resume()
    check(coordinator.state.isRecording, "#47 review: resume without frames keeps recording")
    let resumeHost = RecordingTimelineClock.currentHostTimeSeconds()
    // Segment 0 ended 0.02 s after start; segment 1's first frame came 0.03 s after resume.
    session.segments = [
        RecordingTimelineSegment(startHostTime: start, fileOffset: 0.0, duration: 0.02),
        RecordingTimelineSegment(startHostTime: resumeHost + 0.03, fileOffset: 0.02, duration: nil),
    ]
    try await Task.sleep(for: .milliseconds(80))
    let clickHost = RecordingTimelineClock.currentHostTimeSeconds()
    let expectedClick = 0.02 + (clickHost - (resumeHost + 0.03))
    harness.writer?.appendMouseDown(hostTime: clickHost, mappedPoint: point, button: .left, clickCount: 1)
    await coordinator.stop()
    check(coordinator.state == .idle && session.stopCount == 1, "#47 review: stop still works after a frameless resume")
    if let log = harness.presentedPostStop.first?.1 {
        check(log.events.count == 1 && abs((log.events.first?.timestamp ?? -1) - expectedClick) < 0.001,
              "#47 review: coordinator places events with the session's segments (got \(log.events.map(\.timestamp)))")
    } else {
        check(false, "#47 review: stop shows the post-stop card")
    }

    // Join failure keeps the later parts next to the recording instead of deleting them.
    let output = tempDir.appending(path: "Recording 2026-12-06 at 10.42.18.mp4")
    try Data("part1".utf8).write(to: output)
    let segmentDir = tempDir.appending(path: "segments", directoryHint: .isDirectory)
    try fm.createDirectory(at: segmentDir, withIntermediateDirectories: true)
    let seg1 = segmentDir.appending(path: "segment-1.mp4")
    let seg2 = segmentDir.appending(path: "segment-2.mp4")
    let seg3 = segmentDir.appending(path: "segment-3.mp4")
    try Data("part2".utf8).write(to: seg1)
    try Data().write(to: seg2)
    try Data("part3".utf8).write(to: seg3)
    try Data("older".utf8).write(to: tempDir.appending(path: "Recording 2026-12-06 at 10.42.18 (part 2).mp4"))
    let preserved = ScreenRecordingSession.preserveUnjoinedSegments([seg1, seg2, seg3], besideOutput: output)
    check(preserved.failed.isEmpty, "#47 review: all non-empty parts moved")
    let saved = preserved.saved
    check(saved.map(\.lastPathComponent) == [
        "Recording 2026-12-06 at 10.42.18 (part 2) 2.mp4",
        "Recording 2026-12-06 at 10.42.18 (part 3).mp4",
    ], "#47 review: later parts are saved beside the recording with unique names (got \(saved.map(\.lastPathComponent)))")
    check(saved.allSatisfy { $0.deletingLastPathComponent().standardizedFileURL == tempDir.standardizedFileURL }, "#47 review: parts sit next to the recording")
    check((try? String(contentsOf: saved.last!, encoding: .utf8)) == "part3", "#47 review: saved part keeps its content")
    check((try? String(contentsOf: tempDir.appending(path: "Recording 2026-12-06 at 10.42.18 (part 2).mp4"), encoding: .utf8)) == "older", "#47 review: existing file is not overwritten")
    let message = ScreenRecordingSessionError.segmentJoinFailed(savedParts: saved.map(\.lastPathComponent)).localizedDescription
    check(message.contains("(part 3).mp4") && message.contains("(part 2) 2.mp4"), "#47 review: the error names the saved parts (got \(message))")
}

/// Generates an audio-only MP4 (no video track), simulating a resumed segment with audio but zero screen frames.
private func generateSyntheticAudioOnlyMP4(at url: URL, durationSeconds: Double) async throws {
    let fm = FileManager.default
    if fm.fileExists(atPath: url.path(percentEncoded: false)) {
        try fm.removeItem(at: url)
    }
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let sampleRate = 48_000
    let audioSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 2,
        AVEncoderBitRateKey: 128_000,
    ]
    let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
    audioInput.expectsMediaDataInRealTime = false
    guard writer.canAdd(audioInput) else {
        throw NSError(domain: "SyntheticAudio", code: 1)
    }
    writer.add(audioInput)
    guard writer.startWriting() else {
        throw writer.error ?? NSError(domain: "SyntheticAudio", code: 2)
    }
    writer.startSession(atSourceTime: .zero)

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
    var formatDesc: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(
        allocator: kCFAllocatorDefault,
        asbd: &asbd,
        layoutSize: 0,
        layout: nil,
        magicCookieSize: 0,
        magicCookie: nil,
        extensions: nil,
        formatDescriptionOut: &formatDesc
    )

    let totalSamples = Int(durationSeconds * Double(sampleRate))
    let chunkSize = 1024
    var nextSample = 0
    let stallClock = ContinuousClock()
    var lastProgress = stallClock.now
    while nextSample < totalSamples {
        if writer.status == .failed {
            throw writer.error ?? NSError(domain: "SyntheticAudio", code: 3)
        }
        if audioInput.isReadyForMoreMediaData {
            let count = min(chunkSize, totalSamples - nextSample)
            if let formatDesc,
               let buffer = makeToneSampleBuffer(
                startSample: nextSample,
                sampleCount: count,
                sampleRate: sampleRate,
                frequencyHz: 440.0,
                formatDescription: formatDesc
               ) {
                _ = audioInput.append(buffer)
            }
            nextSample += count
            lastProgress = stallClock.now
        } else {
            if stallClock.now - lastProgress > .seconds(15) {
                writer.cancelWriting()
                throw NSError(domain: "SyntheticAudio", code: 4, userInfo: [NSLocalizedDescriptionKey: "Audio writer stalled"])
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
    audioInput.markAsFinished()
    writer.endSession(atSourceTime: CMTime(seconds: durationSeconds, preferredTimescale: 600))
    await writer.finishWriting()
    if writer.status != .completed {
        throw writer.error ?? NSError(domain: "SyntheticAudio", code: 5)
    }
}

/// Generates an MP4 where audio starts at t = 0 and the first video frame starts at `videoStartSeconds`.
private func generateSyntheticDelayedVideoMP4(
    at url: URL,
    width: Int = 320,
    height: Int = 180,
    fps: Int = 30,
    videoStartSeconds: Double,
    videoFrameCount: Int,
    totalDurationSeconds: Double
) async throws {
    let fm = FileManager.default
    if fm.fileExists(atPath: url.path(percentEncoded: false)) {
        try fm.removeItem(at: url)
    }
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let videoSettings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
    ]
    let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
    videoInput.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: videoInput,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
    )
    let sampleRate = 48_000
    let audioSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 2,
        AVEncoderBitRateKey: 128_000,
    ]
    let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
    audioInput.expectsMediaDataInRealTime = false
    writer.add(videoInput)
    writer.add(audioInput)
    guard writer.startWriting() else {
        throw writer.error ?? NSError(domain: "SyntheticDelayed", code: 1)
    }
    writer.startSession(atSourceTime: .zero)
    guard let pool = adaptor.pixelBufferPool else {
        throw NSError(domain: "SyntheticDelayed", code: 2)
    }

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
    var formatDesc: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(
        allocator: kCFAllocatorDefault,
        asbd: &asbd,
        layoutSize: 0,
        layout: nil,
        magicCookieSize: 0,
        magicCookie: nil,
        extensions: nil,
        formatDescriptionOut: &formatDesc
    )

    let totalAudioSamples = Int(totalDurationSeconds * Double(sampleRate))
    let chunkSize = 1024
    var nextVideoFrame = 0
    var nextAudioSample = 0
    var didFinishVideo = false
    var didFinishAudio = false
    let stallClock = ContinuousClock()
    var lastProgress = stallClock.now
    let videoStartTicks = Int64((videoStartSeconds * 600.0).rounded())
    let frameTicks = Int64(600 / fps)

    while !didFinishVideo || !didFinishAudio {
        var didWork = false
        if writer.status == .failed {
            throw writer.error ?? NSError(domain: "SyntheticDelayed", code: 3)
        }
        if !didFinishVideo && videoInput.isReadyForMoreMediaData {
            if nextVideoFrame < videoFrameCount {
                autoreleasepool {
                    var pixelBufferOut: CVPixelBuffer?
                    if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOut) == kCVReturnSuccess,
                       let pixelBuffer = pixelBufferOut {
                        CVPixelBufferLockBaseAddress(pixelBuffer, [])
                        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                            let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
                            memset(base, Int32((nextVideoFrame * 13) % 255), bpr * height)
                        }
                        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
                        let pts = CMTime(value: videoStartTicks + Int64(nextVideoFrame) * frameTicks, timescale: 600)
                        _ = adaptor.append(pixelBuffer, withPresentationTime: pts)
                    }
                }
                nextVideoFrame += 1
            } else {
                videoInput.markAsFinished()
                didFinishVideo = true
            }
            didWork = true
        }
        if !didFinishAudio && audioInput.isReadyForMoreMediaData {
            if nextAudioSample < totalAudioSamples, let formatDesc {
                let count = min(chunkSize, totalAudioSamples - nextAudioSample)
                if let buffer = makeToneSampleBuffer(
                    startSample: nextAudioSample,
                    sampleCount: count,
                    sampleRate: sampleRate,
                    frequencyHz: 440.0,
                    formatDescription: formatDesc
                ) {
                    _ = audioInput.append(buffer)
                }
                nextAudioSample += count
            } else {
                audioInput.markAsFinished()
                didFinishAudio = true
            }
            didWork = true
        }
        if didWork {
            lastProgress = stallClock.now
        } else {
            if stallClock.now - lastProgress > .seconds(15) {
                writer.cancelWriting()
                throw NSError(domain: "SyntheticDelayed", code: 4, userInfo: [NSLocalizedDescriptionKey: "Delayed video writer stalled"])
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    writer.endSession(atSourceTime: CMTime(seconds: totalDurationSeconds, preferredTimescale: 600))
    await writer.finishWriting()
    if writer.status != .completed {
        throw writer.error ?? NSError(domain: "SyntheticDelayed", code: 5)
    }
}

private func decodedVideoFramePTSs(at url: URL) async throws -> [Double] {
    let asset = AVURLAsset(url: url)
    guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else { return [] }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    ])
    reader.add(output)
    guard reader.startReading() else {
        throw reader.error ?? NSError(domain: "DecodedPTS", code: 1)
    }
    var ptsList: [Double] = []
    while let sample = output.copyNextSampleBuffer() {
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        if pts.isValid, !pts.isIndefinite {
            ptsList.append(pts.seconds)
        }
    }
    return ptsList
}

private func testPausedSegmentSecondReviewIssue47() async throws {
    print("Running testPausedSegmentSecondReviewIssue47...")
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-issue47r2-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let sourceMeta = RecordingEventLog.SourceMetadata(
        mode: .screen, displayID: 1, windowID: nil, windowTitle: nil, applicationName: nil,
        initialGeometry: .init(
            t: 0,
            sourceRect: .init(x: 0, y: 0, width: 640, height: 360),
            displayBounds: .init(x: 0, y: 0, width: 1440, height: 900),
            scaleFactor: 2.0
        )
    )
    let audioMeta = RecordingEventLog.AudioMetadata(systemAudioCaptured: true, microphoneRequested: false, microphoneCaptured: false)

    // 1. Stop while paused: final-pause events are dropped and cursor samples are not clamped to the end.
    do {
        let placements: [JoinedSegmentPlacement?] = [
            JoinedSegmentPlacement(videoStart: 0.0, videoDuration: 4.5),
            JoinedSegmentPlacement(videoStart: 4.5, videoDuration: 4.0),
        ]
        let closedSegments = ScreenRecordingSession.timelineSegments(
            startHostTimes: [100.0, 110.0],
            placements: placements,
            endedPaused: true
        )
        check(closedSegments == [
            RecordingTimelineSegment(startHostTime: 100.0, fileOffset: 0.0, duration: 4.5),
            RecordingTimelineSegment(startHostTime: 110.0, fileOffset: 4.5, duration: 4.0),
        ], "#47 review 2: stop while paused keeps the final segment closed (got \(closedSegments))")

        let writer = RecordingEventLogWriter()
        writer.setFallbackStart(hostTime: 100.0)
        writer.recordVideoFrame(ptsSeconds: 100.0)
        writer.setSegments(closedSegments)

        let activePoint = RecordingCoordinateMapper.MappedPoint(x: 120, y: 240, insideFrame: true)
        let pausedPoint = RecordingCoordinateMapper.MappedPoint(x: 999, y: 888, insideFrame: true)
        for t in [101.0, 104.0, 111.0, 113.9] {
            writer.appendMouseDown(hostTime: t, mappedPoint: activePoint, button: .left, clickCount: 1)
            writer.appendCursorSample(hostTime: t, mappedPoint: activePoint)
        }
        // Stop happens 5 s after the final segment's last frame (114.0), with clicks and 101 cursor samples while paused.
        for t in [115.0, 116.5, 118.0] {
            writer.appendMouseDown(hostTime: t, mappedPoint: pausedPoint, button: .left, clickCount: 1)
        }
        for i in 0..<101 {
            let t = 114.1 + Double(i) * 0.04
            writer.appendCursorSample(hostTime: t, mappedPoint: pausedPoint)
        }

        let log = writer.buildLog(
            videoFileName: "paused-stop.mp4",
            source: sourceMeta,
            videoWidth: 1280, videoHeight: 720, targetFrameRate: 60, scaleFactor: 2.0,
            audio: audioMeta,
            keyTimingEnabled: false,
            encodedDuration: 8.5,
            stopHostTime: 119.0
        )
        let clickTimes = log.events.map(\.timestamp)
        check(clickTimes.count == 4, "#47 review 2: clicks during the final pause are dropped (got \(clickTimes))")
        if clickTimes.count == 4 {
            checkApprox(clickTimes[0], 1.0, "#47 review 2: click 1 at 1.0")
            checkApprox(clickTimes[1], 4.0, "#47 review 2: click 2 at 4.0")
            checkApprox(clickTimes[2], 5.5, "#47 review 2: click 3 at 5.5")
            checkApprox(clickTimes[3], 8.4, "#47 review 2: click 4 at 8.4")
        }
        check(log.cursorSamples.count == 4, "#47 review 2: final-pause cursor samples are dropped, not clamped (got \(log.cursorSamples.count))")
        check(log.cursorSamples.last?.x == 120 && log.cursorSamples.last?.y == 240,
              "#47 review 2: cursor does not jump to pause-time position on the final frame")
    }

    // 2. Frameless audio-only middle segment: joined file offsets shift later segments, and events match the file.
    do {
        let seg0 = tempDir.appending(path: "ao-seg0.mp4")
        let seg1AudioOnly = tempDir.appending(path: "ao-seg1.mp4")
        let seg2 = tempDir.appending(path: "ao-seg2.mp4")
        let joined = tempDir.appending(path: "ao-joined.mp4")

        try await generateSyntheticMP4(at: seg0, width: 320, height: 180, fps: 30, frameCount: 60, includeAudioTone: true)
        try await generateSyntheticAudioOnlyMP4(at: seg1AudioOnly, durationSeconds: 2.0)
        try await generateSyntheticMP4(at: seg2, width: 320, height: 180, fps: 30, frameCount: 60, includeAudioTone: true)
        try fm.copyItem(at: seg0, to: joined)

        let placements = try await ScreenRecordingSession.joinSegments([joined, seg1AudioOnly, seg2], into: joined)
        check(placements.count == 3, "#47 review 2: joinSegments reports a placement slot per input segment")
        check(placements[0] != nil, "#47 review 2: seg0 has video placement")
        check(placements[1] == nil, "#47 review 2: audio-only middle segment has nil video placement")
        check(placements[2] != nil, "#47 review 2: seg2 has video placement")
        if let p0 = placements[0], let p2 = placements[2] {
            checkApprox(p0.videoStart, 0.0, tolerance: 0.05, "#47 review 2: seg0 video starts at 0")
            checkApprox(p0.videoDuration, 2.0, tolerance: 0.1, "#47 review 2: seg0 video lasts ~2 s")
            checkApprox(p2.videoStart, 4.0, tolerance: 0.15, "#47 review 2: seg2 video starts after seg0 + 2 s audio-only seg1 (got \(p2.videoStart))")
            checkApprox(p2.videoDuration, 2.0, tolerance: 0.1, "#47 review 2: seg2 video lasts ~2 s")

            // Verify actual decoded video frame PTS in the joined MP4 matches placements[2].videoStart.
            let framePTSs = try await decodedVideoFramePTSs(at: joined)
            let seg2FirstFramePTS = framePTSs.first { $0 >= 2.5 }
            check(seg2FirstFramePTS != nil, "#47 review 2: joined MP4 contains decoded seg2 frames")
            if let seg2FirstFramePTS {
                checkApprox(seg2FirstFramePTS, p2.videoStart, tolerance: 0.05,
                            "#47 review 2: joined MP4 seg2 first frame PTS (\(seg2FirstFramePTS)) matches placement (\(p2.videoStart))")
            }

            let timeline = ScreenRecordingSession.timelineSegments(
                startHostTimes: [100.0, nil, 120.0],
                placements: placements,
                endedPaused: false
            )
            let writer = RecordingEventLogWriter()
            writer.setFallbackStart(hostTime: 100.0)
            writer.recordVideoFrame(ptsSeconds: 100.0)
            writer.setSegments(timeline)
            let pt = RecordingCoordinateMapper.MappedPoint(x: 10, y: 10, insideFrame: true)
            writer.appendMouseDown(hostTime: 101.0, mappedPoint: pt, button: .left, clickCount: 1)
            writer.appendMouseDown(hostTime: 111.0, mappedPoint: pt, button: .left, clickCount: 1) // during audio-only seg1
            writer.appendMouseDown(hostTime: 121.5, mappedPoint: pt, button: .left, clickCount: 1)

            let joinedDuration = try await AVURLAsset(url: joined).load(.duration).seconds
            let log = writer.buildLog(
                videoFileName: "ao-joined.mp4",
                source: sourceMeta,
                videoWidth: 320, videoHeight: 180, targetFrameRate: 30, scaleFactor: 1.0,
                audio: audioMeta,
                keyTimingEnabled: false,
                encodedDuration: joinedDuration,
                stopHostTime: 122.0
            )
            let times = log.events.map(\.timestamp)
            check(times.count == 2, "#47 review 2: click during audio-only middle segment is dropped (got \(times))")
            if times.count == 2 {
                checkApprox(times[0], 1.0, tolerance: 0.02, "#47 review 2: seg0 click maps to 1.0")
                checkApprox(times[1], p2.videoStart + 1.5, tolerance: 0.02, "#47 review 2: seg2 click maps to file offset + 1.5 (got \(times[1]))")
            }
        }
    }

    // 3. Video track starting at a non-zero offset inside a segment (audio started before first video frame).
    do {
        let seg0 = tempDir.appending(path: "dv-seg0.mp4")
        let seg1Delayed = tempDir.appending(path: "dv-seg1.mp4")
        let joined = tempDir.appending(path: "dv-joined.mp4")

        try await generateSyntheticMP4(at: seg0, width: 320, height: 180, fps: 30, frameCount: 60, includeAudioTone: true)
        try await generateSyntheticDelayedVideoMP4(
            at: seg1Delayed,
            width: 320,
            height: 180,
            fps: 30,
            videoStartSeconds: 0.5,
            videoFrameCount: 45,
            totalDurationSeconds: 2.0
        )
        try fm.copyItem(at: seg0, to: joined)

        let placements = try await ScreenRecordingSession.joinSegments([joined, seg1Delayed], into: joined)
        check(placements.count == 2, "#47 review 2: delayed-video join returns 2 placements")
        if let p0 = placements[0], let p1 = placements[1] {
            checkApprox(p0.videoStart, 0.0, tolerance: 0.05, "#47 review 2: delayed-video test seg0 starts at 0")
            checkApprox(p1.videoStart, 2.5, tolerance: 0.12, "#47 review 2: seg1 videoStart includes the +0.5 s in-segment offset (got \(p1.videoStart))")
            checkApprox(p1.videoDuration, 1.5, tolerance: 0.12, "#47 review 2: seg1 videoDuration excludes the 0.5 s audio-only lead-in (got \(p1.videoDuration))")

            let framePTSs = try await decodedVideoFramePTSs(at: joined)
            let seg1FirstFramePTS = framePTSs.first { $0 >= 2.1 }
            check(seg1FirstFramePTS != nil, "#47 review 2: joined MP4 contains decoded frames from delayed seg1")
            if let seg1FirstFramePTS {
                checkApprox(seg1FirstFramePTS, p1.videoStart, tolerance: 0.05,
                            "#47 review 2: joined MP4 delayed seg1 first frame PTS (\(seg1FirstFramePTS)) matches placement (\(p1.videoStart))")
            }

            let timeline = ScreenRecordingSession.timelineSegments(
                startHostTimes: [100.0, 110.0],
                placements: placements,
                endedPaused: false
            )
            let writer = RecordingEventLogWriter()
            writer.setFallbackStart(hostTime: 100.0)
            writer.recordVideoFrame(ptsSeconds: 100.0)
            writer.setSegments(timeline)
            let pt = RecordingCoordinateMapper.MappedPoint(x: 20, y: 20, insideFrame: true)
            writer.appendMouseDown(hostTime: 111.0, mappedPoint: pt, button: .left, clickCount: 1)
            let joinedDuration = try await AVURLAsset(url: joined).load(.duration).seconds
            let log = writer.buildLog(
                videoFileName: "dv-joined.mp4",
                source: sourceMeta,
                videoWidth: 320, videoHeight: 180, targetFrameRate: 30, scaleFactor: 1.0,
                audio: audioMeta,
                keyTimingEnabled: false,
                encodedDuration: joinedDuration,
                stopHostTime: 111.5
            )
            checkApprox(log.events.first?.timestamp ?? -1, p1.videoStart + 1.0, tolerance: 0.02,
                        "#47 review 2: click in delayed-video segment lands at videoStart + 1.0")
        }

        // Also check leading segment with fileOffset > 0 drops stale pre-video events rather than placing them before videoStart.
        let leadWriter = RecordingEventLogWriter()
        leadWriter.setSegments([RecordingTimelineSegment(startHostTime: 100.0, fileOffset: 0.5, duration: 2.0)])
        check(leadWriter.segmentVideoTime(forHostTime: 99.6) == nil,
              "#47 review 2: event 0.4 s before a delayed first video frame is dropped")
        checkApprox(leadWriter.segmentVideoTime(forHostTime: 99.98) ?? -1, 0.5,
                    "#47 review 2: event within 50 ms of delayed first video frame clamps to fileOffset")
    }

    // 4. Failed moveItem keeps the temp folder and names its path in the error; successful move removes it.
    do {
        let failSegDir = tempDir.appending(path: "segments-fail", directoryHint: .isDirectory)
        try fm.createDirectory(at: failSegDir, withIntermediateDirectories: true)
        let failSeg1 = failSegDir.appending(path: "segment-1.mp4")
        let failSeg2 = failSegDir.appending(path: "segment-2.mp4")
        try Data("unmovable-1".utf8).write(to: failSeg1)
        try Data("unmovable-2".utf8).write(to: failSeg2)

        // Destination parent doesn't exist, forcing FileManager.moveItem to fail deterministically.
        let missingOutput = tempDir.appending(path: "no-such-folder/Recording.mp4")
        let kept = ScreenRecordingSession.keepUnjoinedSegments([failSeg1, failSeg2], besideOutput: missingOutput, segmentDirectory: failSegDir)
        check(kept.saved.isEmpty, "#47 review 2: failed moveItem reports no saved parts")
        check(fm.fileExists(atPath: failSegDir.path(percentEncoded: false)), "#47 review 2: failed moveItem keeps segmentDirectory on disk")
        check(fm.fileExists(atPath: failSeg1.path(percentEncoded: false)) && fm.fileExists(atPath: failSeg2.path(percentEncoded: false)),
              "#47 review 2: unmoved segment files remain intact in segmentDirectory")
        let errText = kept.error.localizedDescription
        check(errText.contains(failSegDir.path(percentEncoded: false)),
              "#47 review 2: error message names the kept temp folder (got \(errText))")

        // When every non-empty part moves, segmentDirectory is cleaned up.
        let okSegDir = tempDir.appending(path: "segments-ok", directoryHint: .isDirectory)
        try fm.createDirectory(at: okSegDir, withIntermediateDirectories: true)
        let okSeg1 = okSegDir.appending(path: "segment-1.mp4")
        try Data("movable-1".utf8).write(to: okSeg1)
        let okOutput = tempDir.appending(path: "MovedRecording.mp4")
        try Data("part0".utf8).write(to: okOutput)
        let moved = ScreenRecordingSession.keepUnjoinedSegments([okSeg1], besideOutput: okOutput, segmentDirectory: okSegDir)
        check(moved.saved.count == 1, "#47 review 2: successful keepUnjoinedSegments moves the part")
        check(!fm.fileExists(atPath: okSegDir.path(percentEncoded: false)),
              "#47 review 2: segmentDirectory is removed when all non-empty parts moved")
        if case let .segmentJoinFailed(parts, keptFolder) = moved.error {
            check(parts == ["MovedRecording (part 2).mp4"] && keptFolder == nil,
                  "#47 review 2: successful keepUnjoinedSegments sets keptFolder = nil")
        } else {
            check(false, "#47 review 2: expected segmentJoinFailed error")
        }
    }

    // 5. Pending host time cleared on close, per-segment delegate callbacks, and per-segment finish liveness.
    do {
        let unexpectedCount = Mutex<Int>(0)
        let bridge = ScreenRecordingSessionBridge(onUnexpectedFailure: { _ in unexpectedCount.withLock { $0 += 1 } })
        let staleError = NSError(domain: "StaleSegmentTest", code: 99, userInfo: [NSLocalizedDescriptionKey: "stale output failed"])

        bridge.handleRecordingDidStart(segment: 0)
        bridge.handleVideoFrame(ptsSeconds: 100.0)
        check(bridge.hasStarted && bridge.currentSegmentIsLive, "#47 review 2: seg0 is started and live")

        // Pause closes seg0; a late failure callback from seg0 while paused must be ignored.
        bridge.clearPendingSegmentStart()
        bridge.markSegmentClosed()
        bridge.handleRecordingDidFail(staleError, segment: 0)
        check(bridge.terminalError == nil && unexpectedCount.withLock { $0 } == 0,
              "#47 review 2: late failure from closed seg0 while paused does not abort the take")

        // Resume opens seg1 (frameless). hasStarted is still true from seg0, but seg1 itself is NOT live.
        let seg1 = bridge.prepareForNextSegment(addedAtHostTime: 105.0)
        check(seg1 == 1, "#47 review 2: prepareForNextSegment advances segment index to 1")
        check(bridge.hasStarted && !bridge.currentSegmentIsLive,
              "#47 review 2: frameless seg1 is not live even though take hasStarted (uses 0.5 s finish wait, not 5 s)")

        // Late callbacks from seg0 cannot mark seg1 live, finished, or failed.
        bridge.handleRecordingDidStart(segment: 0)
        bridge.handleRecordingDidFinish(segment: 0)
        bridge.handleRecordingDidFail(staleError, segment: 0)
        check(!bridge.currentSegmentIsLive, "#47 review 2: late start from seg0 does not mark seg1 live")
        check(!bridge.hasRecordingOutputFinished, "#47 review 2: late finish from seg0 does not mark seg1 finished")
        check(bridge.terminalError == nil && unexpectedCount.withLock { $0 } == 0,
              "#47 review 2: late fail from seg0 does not set terminalError or fire onUnexpectedFailure")

        // Pause closes frameless seg1: clearing pending start prevents a paused-time frame from starting seg1.
        bridge.clearPendingSegmentStart()
        bridge.handleVideoFrame(ptsSeconds: 106.5)
        bridge.markSegmentClosed()
        bridge.handleVideoFrame(ptsSeconds: 107.0)
        check(bridge.laterSegmentFirstFramePTS == [nil],
              "#47 review 2: frames arriving while closing/paused do not become the closed segment's start")

        // Resume opens seg2: seg2's own callbacks work, while late seg1 callbacks are ignored.
        let seg2 = bridge.prepareForNextSegment(addedAtHostTime: 110.0)
        check(seg2 == 2 && !bridge.currentSegmentIsLive, "#47 review 2: seg2 starts not live")
        bridge.handleRecordingDidFinish(segment: seg1)
        bridge.handleRecordingDidFail(staleError, segment: seg1)
        check(!bridge.hasRecordingOutputFinished && bridge.terminalError == nil && unexpectedCount.withLock { $0 } == 0,
              "#47 review 2: late callbacks from seg1 do not affect seg2")
        bridge.handleRecordingDidStart(segment: seg2)
        check(bridge.currentSegmentIsLive, "#47 review 2: seg2's own start marks seg2 live")
        bridge.handleRecordingDidFinish(segment: seg2)
        check(bridge.hasRecordingOutputFinished, "#47 review 2: seg2's own finish marks seg2 finished")
    }

    // 6. Cosmetic: event-log unreadable error drops parentheses and lowercases the system reason.
    do {
        let err = RecordingExportError.eventLogUnreadable(
            tempDir.appending(path: "test.events.json"),
            reason: "The data isn’t in the correct format."
        )
        let desc = err.localizedDescription
        check(desc == "Cursor and zoom data couldn’t be read: the data isn’t in the correct format.",
              "#47 review 2: event-log error lowercases system reason without parentheses (got \(desc))")
    }
}

// MARK: - UI-5 Recording Start Tests (#48)

private func testRecordingStartIssue48(screenshotDir: URL?) async throws {
    print("Running testRecordingStartIssue48...")
    let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)

    // 1. Selection geometry: drag, aspect lock, 8-handle resize, clamping, nudging, even pixel sizes.
    do {
        // Freeform drag clamped to display bounds
        let dragged = RecordingAreaGeometry.rectFromDrag(
            origin: CGPoint(x: 100, y: 100),
            current: CGPoint(x: 1600, y: 1050),
            aspectRatio: nil,
            in: bounds
        )
        checkApprox(Double(dragged.minX), 100, "#48: drag origin X preserved")
        checkApprox(Double(dragged.minY), 100, "#48: drag origin Y preserved")
        checkApprox(Double(dragged.maxX), 1440, "#48: drag clamps maxX to display bounds")
        checkApprox(Double(dragged.maxY), 900, "#48: drag clamps maxY to display bounds")

        // Aspect-locked drag (16:9)
        let lockedDrag = RecordingAreaGeometry.rectFromDrag(
            origin: CGPoint(x: 200, y: 200),
            current: CGPoint(x: 840, y: 700),
            aspectRatio: RecordingAreaAspectPreset.widescreen16x9.ratio,
            in: bounds
        )
        checkApprox(Double(lockedDrag.width / lockedDrag.height), 16.0 / 9.0, tolerance: 0.01, "#48: aspect-locked drag preserves 16:9 ratio")
        check(bounds.contains(lockedDrag), "#48: aspect-locked drag stays inside bounds")

        // Apply every preset ratio and verify bounds + ratio
        let baseRect = CGRect(x: 300, y: 200, width: 600, height: 400)
        for preset in RecordingAreaAspectPreset.allCases {
            if let ratio = preset.ratio {
                let fitted = RecordingAreaGeometry.applyAspectRatio(ratio, to: baseRect, in: bounds)
                check(bounds.contains(fitted), "#48: applyAspectRatio(\(preset.title)) stays inside bounds")
                checkApprox(Double(fitted.width / fitted.height), ratio, tolerance: 0.01, "#48: applyAspectRatio(\(preset.title)) matches ratio")
            }
        }

        // All 8 resize handles (freeform + aspect-locked 4:3 + clamping)
        for handle in RecordingAreaResizeHandle.allCases {
            let farTarget: CGPoint = switch handle {
            case .topLeft: CGPoint(x: -50, y: 1100)
            case .top: CGPoint(x: 600, y: 1100)
            case .topRight: CGPoint(x: 1700, y: 1100)
            case .right: CGPoint(x: 1700, y: 400)
            case .bottomRight: CGPoint(x: 1700, y: -50)
            case .bottom: CGPoint(x: 600, y: -50)
            case .bottomLeft: CGPoint(x: -50, y: -50)
            case .left: CGPoint(x: -50, y: 400)
            }
            let freeResized = RecordingAreaGeometry.resize(baseRect, handle: handle, to: farTarget, aspectRatio: nil, in: bounds)
            check(bounds.contains(freeResized), "#48: freeform resize(\(handle)) clamped to display bounds")
            check(freeResized.width >= RecordingAreaGeometry.minimumSize && freeResized.height >= RecordingAreaGeometry.minimumSize,
                  "#48: freeform resize(\(handle)) respects minimum size")

            let lockedResized = RecordingAreaGeometry.resize(
                baseRect,
                handle: handle,
                to: farTarget,
                aspectRatio: RecordingAreaAspectPreset.standard4x3.ratio,
                in: bounds
            )
            check(bounds.contains(lockedResized), "#48: locked resize(\(handle)) clamped to display bounds")
            checkApprox(Double(lockedResized.width / lockedResized.height), 4.0 / 3.0, tolerance: 0.02,
                        "#48: locked resize(\(handle)) keeps 4:3 ratio even when hitting display edge")
        }

        // Collapse attempt enforces minimum size
        let tinyResized = RecordingAreaGeometry.resize(
            baseRect,
            handle: .topRight,
            to: CGPoint(x: 302, y: 202),
            aspectRatio: nil,
            in: bounds
        )
        checkApprox(Double(tinyResized.width), RecordingAreaGeometry.minimumSize, "#48: minimum width enforced on resize")
        checkApprox(Double(tinyResized.height), RecordingAreaGeometry.minimumSize, "#48: minimum height enforced on resize")

        // Nudging: 1 pt and Shift = 10 pt, clamping to bounds without shrinking
        let nudge1 = RecordingAreaGeometry.nudge(baseRect, dx: RecordingAreaGeometry.arrowNudgeStep, dy: -RecordingAreaGeometry.arrowNudgeStep, in: bounds)
        checkApprox(Double(nudge1.origin.x), 301, "#48: 1 pt nudge right")
        checkApprox(Double(nudge1.origin.y), 199, "#48: 1 pt nudge down")
        checkApprox(Double(nudge1.width), 600, "#48: nudge preserves width")
        checkApprox(Double(nudge1.height), 400, "#48: nudge preserves height")

        let nudge10 = RecordingAreaGeometry.nudge(baseRect, dx: -RecordingAreaGeometry.shiftArrowNudgeStep, dy: RecordingAreaGeometry.shiftArrowNudgeStep, in: bounds)
        checkApprox(Double(nudge10.origin.x), 290, "#48: 10 pt Shift-nudge left")
        checkApprox(Double(nudge10.origin.y), 210, "#48: 10 pt Shift-nudge up")

        let edgeRect = CGRect(x: 1440 - 200, y: 900 - 150, width: 200, height: 150)
        let clampedNudge = RecordingAreaGeometry.nudge(edgeRect, dx: 50, dy: 50, in: bounds)
        checkApprox(Double(clampedNudge.maxX), 1440, "#48: nudge clamps at right display edge")
        checkApprox(Double(clampedNudge.maxY), 900, "#48: nudge clamps at top display edge")
        checkApprox(Double(clampedNudge.width), 200, "#48: edge-clamped nudge preserves width")
        checkApprox(Double(clampedNudge.height), 150, "#48: edge-clamped nudge preserves height")

        // Even pixel sizes + size input parser
        let oddPointRect = CGRect(x: 100, y: 100, width: 333.3, height: 221.7)
        let (px1xW, px1xH) = RecordingAreaGeometry.evenPixelDimensions(for: oddPointRect, scaleFactor: 1.0)
        check(px1xW % 2 == 0 && px1xH % 2 == 0, "#48: 1x pixel dimensions are even (\(px1xW)x\(px1xH))")
        let (px2xW, px2xH) = RecordingAreaGeometry.evenPixelDimensions(for: oddPointRect, scaleFactor: 2.0)
        check(px2xW % 2 == 0 && px2xH % 2 == 0, "#48: 2x pixel dimensions are even (\(px2xW)x\(px2xH))")

        let parsed1 = RecordingAreaGeometry.parseSizeInput("1920 × 1080")
        check(parsed1?.width == 1920 && parsed1?.height == 1080, "#48: parses '1920 × 1080'")
        let parsed2 = RecordingAreaGeometry.parseSizeInput("1280x720")
        check(parsed2?.width == 1280 && parsed2?.height == 720, "#48: parses '1280x720'")
        let parsed3 = RecordingAreaGeometry.parseSizeInput("800, 600")
        check(parsed3?.width == 800 && parsed3?.height == 600, "#48: parses '800, 600'")
        check(RecordingAreaGeometry.parseSizeInput("abc") == nil, "#48: rejects invalid size text")
        check(RecordingAreaGeometry.parseSizeInput("0 x 100") == nil, "#48: rejects zero size text")

        let appliedOdd = RecordingAreaGeometry.applyPixelSize(width: 1001, height: 503, to: baseRect, scaleFactor: 2.0, in: bounds)
        let (appliedW, appliedH) = RecordingAreaGeometry.evenPixelDimensions(for: appliedOdd, scaleFactor: 2.0)
        check(appliedW % 2 == 0 && appliedH % 2 == 0, "#48: applyPixelSize produces even pixels (\(appliedW)x\(appliedH))")
        check(bounds.contains(appliedOdd), "#48: applyPixelSize clamps inside display bounds")

        let appliedHuge = RecordingAreaGeometry.applyPixelSize(width: 9999, height: 9999, to: baseRect, scaleFactor: 2.0, in: bounds)
        check(bounds.contains(appliedHuge), "#48: oversized pixel input clamps inside display bounds")

        // Hit-testing all 8 handles
        for handle in RecordingAreaResizeHandle.allCases {
            let pt = handle.position(on: baseRect)
            check(RecordingAreaGeometry.hitTestHandle(at: pt, selection: baseRect) == handle,
                  "#48: hitTestHandle finds \(handle)")
        }

        // Inline bar placement: below, above fallback, near-fullscreen inside fallback
        let barSize = CGSize(width: 560, height: 40)
        let belowOrigin = RecordingAreaGeometry.inlineBarOrigin(barSize: barSize, selection: CGRect(x: 400, y: 200, width: 500, height: 400), in: bounds)
        check(Double(belowOrigin.y) < 200 && Double(belowOrigin.y) >= 12, "#48: inline bar sits below selection when room exists")
        let aboveOrigin = RecordingAreaGeometry.inlineBarOrigin(barSize: barSize, selection: CGRect(x: 400, y: 20, width: 500, height: 400), in: bounds)
        check(Double(aboveOrigin.y) > 420, "#48: inline bar moves above selection when near bottom edge")
        let insideOrigin = RecordingAreaGeometry.inlineBarOrigin(barSize: barSize, selection: CGRect(x: 10, y: 10, width: 1420, height: 880), in: bounds)
        check(Double(insideOrigin.y) >= 12 && Double(insideOrigin.y) + Double(barSize.height) <= 888, "#48: inline bar stays clamped on near-fullscreen selection")
    }

    // 2. Last-area persistence per display (isolated ephemeral UserDefaults suite).
    do {
        let suiteName = "com.choiruladamm.macsnap.tests.area-memory.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let display1: CGDirectDisplayID = 101
        let display2: CGDirectDisplayID = 202
        check(!RecordingAreaMemory.hasSavedArea(for: display1, in: defaults), "#48: no saved area initially")
        check(RecordingAreaMemory.load(for: display1, clampedTo: bounds, in: defaults) == nil, "#48: load returns nil initially")

        let rect1 = CGRect(x: 120, y: 140, width: 640, height: 360)
        let rect2 = CGRect(x: 40, y: 80, width: 800, height: 600)
        RecordingAreaMemory.save(rect1, for: display1, in: defaults)
        RecordingAreaMemory.save(rect2, for: display2, in: defaults)

        check(RecordingAreaMemory.hasSavedArea(for: display1, in: defaults), "#48: display 1 saved area exists")
        let loaded1 = RecordingAreaMemory.load(for: display1, clampedTo: bounds, in: defaults)
        let loaded2 = RecordingAreaMemory.load(for: display2, clampedTo: bounds, in: defaults)
        check(loaded1 == rect1, "#48: display 1 area round-trips")
        check(loaded2 == rect2, "#48: display 2 area round-trips independently")

        // Clamping when display shrinks
        let smallerBounds = CGRect(x: 0, y: 0, width: 500, height: 400)
        let clampedLoaded = RecordingAreaMemory.load(for: display2, clampedTo: smallerBounds, in: defaults)
        check(clampedLoaded != nil && smallerBounds.contains(clampedLoaded!), "#48: loaded area clamps when display bounds shrink")

        // Ignores undersized rects
        RecordingAreaMemory.save(CGRect(x: 10, y: 10, width: 8, height: 8), for: display1, in: defaults)
        check(RecordingAreaMemory.load(for: display1, clampedTo: bounds, in: defaults) == rect1, "#48: undersized rect does not overwrite saved area")
    }

    // 3. Countdown duration mapping & legacy UserDefaults compatibility.
    do {
        check(RecordingCountdownDuration.off.seconds == 0 && !RecordingCountdownDuration.off.isEnabled, "#48: Off maps to 0 s")
        check(RecordingCountdownDuration.three.seconds == 3 && RecordingCountdownDuration.three.isEnabled, "#48: 3 s maps to 3")
        check(RecordingCountdownDuration.five.seconds == 5 && RecordingCountdownDuration.five.isEnabled, "#48: 5 s maps to 5")
        check(RecordingCountdownDuration.ten.seconds == 10 && RecordingCountdownDuration.ten.isEnabled, "#48: 10 s maps to 10")

        check(RecordingCountdownDuration.resolve(storedSeconds: nil, legacyEnabled: nil) == .three, "#48: default countdown is 3 s")
        check(RecordingCountdownDuration.resolve(storedSeconds: nil, legacyEnabled: false) == .off, "#48: legacy false migrates to Off")
        check(RecordingCountdownDuration.resolve(storedSeconds: nil, legacyEnabled: true) == .three, "#48: legacy true migrates to 3 s")
        check(RecordingCountdownDuration.resolve(storedSeconds: 5, legacyEnabled: false) == .five, "#48: explicit 5 s overrides legacy bool")
        check(RecordingCountdownDuration.resolve(storedSeconds: 10, legacyEnabled: true) == .ten, "#48: explicit 10 s maps to .ten")
        check(RecordingCountdownDuration.resolve(storedSeconds: 0, legacyEnabled: true) == .off, "#48: explicit 0 maps to .off")
        check(RecordingCountdownDuration.resolve(storedSeconds: 99, legacyEnabled: false) == .off, "#48: unsupported seconds falls back to legacy bool")

        let suiteName = "com.choiruladamm.macsnap.tests.countdown.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(false, forKey: AppPreferences.recordingCountdownKey)
        check(AppPreferences.countdownDuration(from: defaults) == .off, "#48: AppPreferences reads legacy disabled countdown as .off")
        AppPreferences.syncCountdownPreferenceIfNeeded(in: defaults)
        check(defaults.integer(forKey: AppPreferences.recordingCountdownSecondsKey) == 0, "#48: sync migrates legacy disabled countdown to 0")

        AppPreferences.setCountdownDuration(.ten, in: defaults)
        check(AppPreferences.countdownDuration(from: defaults) == .ten, "#48: AppPreferences persists 10 s")
        check(defaults.bool(forKey: AppPreferences.recordingCountdownKey) == true, "#48: legacy bool stays synced true for 10 s")
        AppPreferences.setCountdownDuration(.off, in: defaults)
        check(defaults.bool(forKey: AppPreferences.recordingCountdownKey) == false, "#48: legacy bool stays synced false for Off")
    }

    // 4. New hotkey does not clash with any existing shortcut.
    do {
        let allSpecs = DefaultShortcutCatalog.all
        let uniqueNames = Set(allSpecs.map(\.name))
        check(uniqueNames.count == allSpecs.count, "#48: all shortcut names are unique")

        let boundSpecs = allSpecs.compactMap { spec -> (String, DefaultShortcutSpec.Binding)? in
            guard let binding = spec.bindingKey else { return nil }
            return (spec.name, binding)
        }
        let uniqueBindings = Set(boundSpecs.map(\.1))
        check(uniqueBindings.count == boundSpecs.count, "#48: every default shortcut binding is unique (no clashes)")

        let toolbarSpec = DefaultShortcutCatalog.openRecordingToolbar
        check(toolbarSpec.bindingKey != nil, "#48: openRecordingToolbar has a default shortcut")
        let otherBindings = Set(allSpecs.filter { $0.name != toolbarSpec.name }.compactMap(\.bindingKey))
        check(!otherBindings.contains(toolbarSpec.bindingKey!), "#48: openRecordingToolbar shortcut does not clash with any existing shortcut")
    }

    // 5. Window picker Tab / Shift-Tab cycling & toolbar origin placement.
    do {
        let ids: [CGWindowID] = [10, 20, 30]
        check(RecordingWindowPickerCycle.nextWindowID(in: ids, current: nil, reverse: false) == 10, "#48: Tab from nil picks frontmost window")
        check(RecordingWindowPickerCycle.nextWindowID(in: ids, current: nil, reverse: true) == 30, "#48: Shift-Tab from nil picks backmost window")
        check(RecordingWindowPickerCycle.nextWindowID(in: ids, current: 10, reverse: false) == 20, "#48: Tab advances forward")
        check(RecordingWindowPickerCycle.nextWindowID(in: ids, current: 30, reverse: false) == 10, "#48: Tab wraps around")
        check(RecordingWindowPickerCycle.nextWindowID(in: ids, current: 10, reverse: true) == 30, "#48: Shift-Tab wraps backward")
        check(RecordingWindowPickerCycle.nextWindowID(in: [], current: nil, reverse: false) == nil, "#48: empty window list returns nil")

        let toolbarOrigin = RecordingToolbarController.origin(
            panelSize: CGSize(width: 620, height: 44),
            visibleFrame: CGRect(x: 0, y: 70, width: 1440, height: 805)
        )
        checkApprox(Double(toolbarOrigin.x), (1440 - 620) / 2.0, "#48: toolbar centers horizontally on active screen")
        checkApprox(Double(toolbarOrigin.y), 98, "#48: toolbar sits above bottom of visibleFrame")

        // Shelf drag-to-dock: nearest edge by centre, kept height, clamped on screen.
        let shelfScreen = CGRect(x: 0, y: 0, width: 1470, height: 923)
        check(ShelfEdge.nearest(toMidX: 300, in: shelfScreen) == .leading, "shelf dropped left of centre docks to the left edge")
        check(ShelfEdge.nearest(toMidX: 1000, in: shelfScreen) == .trailing, "shelf dropped right of centre docks to the right edge")
        let shelfMid = ShelfEdge.leading.panelOrigin(for: CGSize(width: 276, height: 256), in: shelfScreen)
        checkApprox(Double(shelfMid.y), (923 - 256) / 2.0, tolerance: 1, "shelf default stays vertically centred")
        let shelfHigh = ShelfEdge.trailing.panelOrigin(for: CGSize(width: 276, height: 256), in: shelfScreen, centerYFraction: 0.8)
        checkApprox(Double(shelfHigh.y), 923 * 0.8 - 128, tolerance: 1, "shelf keeps the height it was dropped at")
        let shelfTop = ShelfEdge.trailing.panelOrigin(for: CGSize(width: 276, height: 256), in: shelfScreen, centerYFraction: 1)
        check(shelfTop.y + 256 <= 923, "shelf dropped at the very top stays on screen")

        // Countdown created at size 0 then grown to 288×214: stays centred on its target.
        let countdownOrigin = CountdownPanel.centeredOrigin(size: CGSize(width: 288, height: 214), center: CGPoint(x: 735, y: 478), bounds: CGRect(x: 16, y: 16, width: 1438, height: 891))
        checkApprox(Double(countdownOrigin.x), 591, "countdown stays horizontally centred after growing")
        checkApprox(Double(countdownOrigin.y), 371, "countdown stays vertically centred after growing")

        // Post-stop card created at width 0 then grown to 340: it keeps its bottom-right corner on screen.
        let cardBounds = CGRect(x: 12, y: 12, width: 1446, height: 899)
        let cardOrigin = RecordingPostStopPanel.pinnedOrigin(size: CGSize(width: 340, height: 113), bottomRight: CGPoint(x: 1450, y: 20), bounds: cardBounds)
        checkApprox(Double(cardOrigin.x), 1110, "post-stop card keeps its right edge when it grows")
        checkApprox(Double(cardOrigin.y), 20, "post-stop card keeps its bottom edge when it grows")
        let tallCard = RecordingPostStopPanel.pinnedOrigin(size: CGSize(width: 340, height: 2000), bottomRight: CGPoint(x: 1450, y: 20), bounds: cardBounds)
        checkApprox(Double(tallCard.y), 12, "oversized post-stop card clamps to the bottom of its bounds")

        // Placed before SwiftUI sized it (height 0), then grown to 44: bottom edge stays put, fully on screen.
        let screen = CGRect(x: 0, y: 0, width: 1470, height: 923)
        let placed = RecordingToolbarController.origin(panelSize: CGSize(width: 637, height: 0), visibleFrame: screen)
        let grown = RecordingToolbarController.anchoredOrigin(
            panelSize: CGSize(width: 637, height: 44),
            anchorMidX: placed.x + 637 / 2,
            anchorMinY: placed.y,
            visibleFrame: screen
        )
        checkApprox(Double(grown.y), Double(placed.y), "toolbar keeps its bottom edge when it grows after placement")
        check(grown.y >= screen.minY && grown.y + 44 <= screen.maxY, "grown toolbar stays inside visibleFrame")
        let dragged = RecordingToolbarController.anchoredOrigin(
            panelSize: CGSize(width: 637, height: 70),
            anchorMidX: 300,
            anchorMinY: 900,
            visibleFrame: screen
        )
        check(dragged.x >= 12 && dragged.y + 70 <= screen.maxY - 12 + 0.5, "anchored toolbar clamps inside the screen after a drag near an edge")
    }

    // 6. Coordinator toolbar lifecycle + countdown .off skips countdown.
    do {
        var toolbarVisible = false
        var toolbarShowCount = 0
        var toolbarHideCount = 0
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "macsnap-test-ui5-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let target = makeStubTarget(mode: .screen)
        var deps = RecordingCoordinator.Dependencies(
            hasScreenPermission: { true },
            requestScreenPermission: {},
            selectTarget: { _ in target },
            recordSystemAudio: { true },
            recordMicrophone: { false },
            requestMicrophoneAccess: { false },
            countdownDuration: { .off },
            recordingFrameRate: { .fps60 },
            showCaptureNotification: { false },
            prepareSaveFolder: { tempDir },
            makeSession: { _, url, _, _, _, _ in
                StubRecordingSession(
                    onStart: {
                        try? Data("fake-mp4".utf8).write(to: url)
                    },
                    onStop: {
                        RecordingSessionStopResult(
                            timing: RecordingSessionTiming(
                                firstVideoFramePTS: 100.0,
                                fallbackStartHostTime: 100.0,
                                lastVideoFramePTS: 101.0,
                                recordedDuration: 1.0
                            )
                        )
                    }
                )
            },
            startEventMonitor: { _, _, _ in
                RecordingCoordinator.EventMonitorHandle(stop: {}, isKeyTimingEnabled: { false })
            },
            postNotification: { _, _ in }
        )
        deps.isToolbarVisible = { toolbarVisible }
        deps.showToolbar = { (_: @escaping (RecordingSourceMode) -> Void) in
            toolbarVisible = true
            toolbarShowCount += 1
        }
        deps.hideToolbar = {
            if toolbarVisible {
                toolbarVisible = false
                toolbarHideCount += 1
            }
        }

        let coordinator = RecordingCoordinator(dependencies: deps)
        coordinator.toggleToolbar()
        check(toolbarVisible && toolbarShowCount == 1, "#48: toggleToolbar opens toolbar when idle")
        coordinator.toggleToolbar()
        check(!toolbarVisible && toolbarHideCount == 1, "#48: second toggleToolbar closes toolbar")

        coordinator.openToolbar()
        await coordinator.start(.screen)
        check(!toolbarVisible, "#48: starting recording hides toolbar")
        check(coordinator.state.isRecording, "#48: countdownDuration .off skips countdown and enters recording")
        await coordinator.stop()
        check(coordinator.state.isIdle, "#48: coordinator returns to idle after stop")
    }

    // 7. Library hover-bar trash button multi-selection label.
    do {
        check(LibraryHoverActionBar.trashLabel(for: 0) == "Move to Trash", "#48: trash label for 0 targets")
        check(LibraryHoverActionBar.trashLabel(for: 1) == "Move to Trash", "#48: trash label for single target")
        check(LibraryHoverActionBar.trashLabel(for: 2) == "Move 2 Items to Trash", "#48: trash label for 2 targets")
        check(LibraryHoverActionBar.trashLabel(for: 3) == "Move 3 Items to Trash", "#48: trash label for 3 targets")
    }

    // 8. Review fixes: repeated toolbar open refreshes mic/devices/meter, key-monitor window scope,
    //    stale mic device ID fallback, and countdown singular/plural accessibility label.
    do {
        var stubAuthStatus: AVAuthorizationStatus = .notDetermined
        var stubDevices = [
            RecordingAudioInputDevice(id: "built-in", name: "Built-in Mic", isDefault: true),
        ]
        var meterUpdates: [(enabled: Bool, deviceID: String?, authorized: Bool)] = []
        var meterStopCount = 0

        let sessionModel = RecordingToolbarSessionModel(
            authorizationStatusProvider: { stubAuthStatus },
            devicesProvider: { stubDevices },
            meterUpdater: { enabled, deviceID, authorized in
                meterUpdates.append((enabled, deviceID, authorized))
            },
            meterStopper: {
                meterStopCount += 1
            }
        )

        // First open: permission not determined, USB mic not connected yet -> stale ID falls back to nil, meter not authorized.
        sessionModel.didPresent(isMicrophoneEnabled: true, selectedDeviceID: "usb-mic")
        check(sessionModel.isPresented && sessionModel.presentationCount == 1, "#48 review: first present increments counter")
        check(sessionModel.microphoneAvailability == .notDetermined, "#48 review: initial mic availability is notDetermined")
        check(meterUpdates.count == 1 && meterUpdates[0].authorized == false && meterUpdates[0].deviceID == nil,
              "#48 review: first open does not authorize meter and drops stale device ID")

        // Dismiss stops meter.
        sessionModel.didDismiss()
        check(!sessionModel.isPresented && meterStopCount == 1, "#48 review: dismiss stops meter")

        // Permission is granted during Record and USB mic is plugged in before second open.
        stubAuthStatus = .authorized
        stubDevices.append(RecordingAudioInputDevice(id: "usb-mic", name: "Studio USB Mic", isDefault: false))

        // Second open reuses the panel: must refresh permission, device list, and restart the meter!
        sessionModel.didPresent(isMicrophoneEnabled: true, selectedDeviceID: "usb-mic")
        check(sessionModel.isPresented && sessionModel.presentationCount == 2, "#48 review: second present increments counter")
        check(sessionModel.microphoneAvailability == .available, "#48 review: second open refreshes mic availability to available")
        check(sessionModel.availableMicrophones.count == 2, "#48 review: second open refreshes available devices")
        check(meterUpdates.count == 2 && meterUpdates[1].enabled == true && meterUpdates[1].authorized == true && meterUpdates[1].deviceID == "usb-mic",
              "#48 review: second open restarts meter with refreshed permission and newly connected USB device")

        // Key-monitor window check: only intercept events targeting the toolbar's own panel.
        let panelToken = NSObject()
        let settingsWindowToken = NSObject()
        let panelID = ObjectIdentifier(panelToken)
        let settingsID = ObjectIdentifier(settingsWindowToken)
        check(RecordingToolbarController.shouldInterceptKeyEvent(isVisible: true, eventWindowID: panelID, panelID: panelID),
              "#48 review: key monitor handles event targeting visible toolbar panel")
        check(!RecordingToolbarController.shouldInterceptKeyEvent(isVisible: true, eventWindowID: settingsID, panelID: panelID),
              "#48 review: key monitor ignores Return/Esc from Settings or another window")
        check(!RecordingToolbarController.shouldInterceptKeyEvent(isVisible: true, eventWindowID: nil, panelID: panelID),
              "#48 review: key monitor ignores events without a window")
        check(!RecordingToolbarController.shouldInterceptKeyEvent(isVisible: false, eventWindowID: panelID, panelID: panelID),
              "#48 review: key monitor ignores events while toolbar is hidden")

        // Stale mic device ID fallback.
        check(RecordingAudioInputDevice.resolvedDeviceID(savedID: "usb-mic", availableIDs: ["built-in", "usb-mic"]) == "usb-mic",
              "#48 review: connected mic device ID is kept")
        check(RecordingAudioInputDevice.resolvedDeviceID(savedID: "unplugged-mic", availableIDs: ["built-in"]) == nil,
              "#48 review: unplugged/stale mic device ID falls back to system default (nil)")
        check(RecordingAudioInputDevice.resolvedDeviceID(savedID: "   ", availableIDs: ["built-in"]) == nil,
              "#48 review: whitespace-only device ID falls back to nil")
        check(RecordingAudioInputDevice.resolvedDeviceID(savedID: nil, availableIDs: ["built-in"]) == nil,
              "#48 review: nil device ID stays nil")

        // Countdown singular / plural accessibility label.
        check(RecordingCountdownView.accessibilityLabel(for: 1) == "Recording starts in 1 second",
              "#48 review: countdown accessibility label uses singular for 1 second")
        check(RecordingCountdownView.accessibilityLabel(for: 3) == "Recording starts in 3 seconds",
              "#48 review: countdown accessibility label uses plural for 3 seconds")
    }

    // 8. Optional offscreen screenshots (light + dark) for PR #48 documentation.
    if let screenshotDir {
        try FileManager.default.createDirectory(at: screenshotDir, withIntermediateDirectories: true)
        try renderRecordingStartScreenshots(to: screenshotDir)
    }
}

private func renderRecordingStartScreenshots(to dir: URL) throws {
    let appearances: [(suffix: String, appearance: NSAppearance.Name)] = [
        ("light", .aqua),
        ("dark", .darkAqua),
    ]

    let sampleDevices = [
        RecordingAudioInputDevice(id: "built-in", name: "MacBook Pro Microphone", isDefault: true),
        RecordingAudioInputDevice(id: "usb-mic", name: "Studio USB Mic", isDefault: false),
    ]

    let toolbarState = RecordingToolbarState(
        mode: .area,
        isMicrophoneEnabled: true,
        microphoneAvailability: .available,
        microphoneLevel: 0.68,
        selectedMicrophoneDeviceID: nil,
        availableMicrophones: sampleDevices,
        isSystemAudioEnabled: true,
        countdownDuration: .three,
        zoomStyle: .follow,
        showRecordingControls: true
    )

    let deniedToolbarState = RecordingToolbarState(
        mode: .screen,
        isMicrophoneEnabled: false,
        microphoneAvailability: .unavailable,
        microphoneLevel: 0,
        selectedMicrophoneDeviceID: nil,
        availableMicrophones: sampleDevices,
        isSystemAudioEnabled: true,
        countdownDuration: .five,
        zoomStyle: .clicks,
        showRecordingControls: true
    )

    let sampleIcon = NSWorkspace.shared.icon(forFile: "/System/Applications/Notes.app")

    for entry in appearances {
        let isDark = entry.appearance == .darkAqua
        let canvasBackdrop = LinearGradient(
            colors: isDark
                ? [Color(red: 0.12, green: 0.15, blue: 0.22), Color(red: 0.18, green: 0.16, blue: 0.28)]
                : [Color(red: 0.78, green: 0.85, blue: 0.94), Color(red: 0.88, green: 0.84, blue: 0.93)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )

        // 1. Recording toolbar (normal + mic unavailable)
        let toolbarCard = ZStack {
            canvasBackdrop
            RecordingToolbarView(state: toolbarState)
                .environment(\.recordingSurfaceUsesMaterial, true)
                .shadow(color: .black.opacity(0.22), radius: 14, y: 5)
        }
        try renderOffscreenView(
            toolbarCard,
            size: CGSize(width: 740, height: 104),
            appearance: entry.appearance,
            to: dir.appending(path: "toolbar-\(entry.suffix).png")
        )

        let deniedCard = ZStack {
            canvasBackdrop
            RecordingToolbarView(state: deniedToolbarState)
                .environment(\.recordingSurfaceUsesMaterial, true)
                .shadow(color: .black.opacity(0.22), radius: 14, y: 5)
        }
        try renderOffscreenView(
            deniedCard,
            size: CGSize(width: 740, height: 104),
            appearance: entry.appearance,
            to: dir.appending(path: "toolbar-mic-denied-\(entry.suffix).png")
        )

        // 2. Area selection with handles + size pill + inline bar
        try renderOffscreenAreaSelection(
            size: CGSize(width: 820, height: 500),
            appearance: entry.appearance,
            to: dir.appending(path: "area-selection-\(entry.suffix).png")
        )

        // 3. Window picker badge + hint over dimmed backdrop
        let windowPickerMock = ZStack {
            canvasBackdrop
            // Simulated target window
            RoundedRectangle(cornerRadius: 12)
                .fill(isDark ? Color(white: 0.16) : Color(white: 0.97))
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 6) {
                        Circle().fill(.red.opacity(0.85)).frame(width: 10, height: 10)
                        Circle().fill(.yellow.opacity(0.85)).frame(width: 10, height: 10)
                        Circle().fill(.green.opacity(0.85)).frame(width: 10, height: 10)
                    }
                    .padding(12)
                }
                .frame(width: 440, height: 240)
                .offset(y: -18)
                .shadow(color: .black.opacity(0.25), radius: 14, y: 6)

            // Dimmed outer mask leaving the highlighted window crisp (even-odd fill matching WindowPickerView)
            GeometryReader { proxy in
                let fullRect = CGRect(origin: .zero, size: proxy.size)
                let windowRect = CGRect(
                    x: (proxy.size.width - 440) / 2,
                    y: (proxy.size.height - 240) / 2 - 18,
                    width: 440,
                    height: 240
                )
                Path { path in
                    path.addRect(fullRect)
                    path.addRoundedRect(in: windowRect, cornerSize: CGSize(width: 12, height: 12))
                }
                .fill(Color.black.opacity(0.45), style: FillStyle(eoFill: true))
            }

            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.accentColor, lineWidth: 2.5)
                .frame(width: 440, height: 240)
                .offset(y: -18)

            RecordingWindowPickerBadgeView(
                appName: "Notes",
                windowTitle: "Product Launch Demo — Q2 Script",
                appIcon: sampleIcon
            )
            .environment(\.recordingSurfaceUsesMaterial, true)
            .offset(y: -18)

            VStack {
                Spacer()
                RecordingWindowPickerHintView()
                    .environment(\.recordingSurfaceUsesMaterial, true)
                    .padding(.bottom, 18)
            }
        }
        try renderOffscreenView(
            windowPickerMock,
            size: CGSize(width: 680, height: 390),
            appearance: entry.appearance,
            to: dir.appending(path: "window-picker-\(entry.suffix).png")
        )

        // 4. Countdown plate + progress ring + hint
        let countdownMock = ZStack {
            canvasBackdrop
            RecordingCountdownView(remaining: 3, total: 3, ringProgress: 0.68)
                .environment(\.recordingSurfaceUsesMaterial, true)
                .shadow(color: .black.opacity(0.24), radius: 16, y: 6)
        }
        try renderOffscreenView(
            countdownMock,
            size: CGSize(width: 420, height: 270),
            appearance: entry.appearance,
            to: dir.appending(path: "countdown-\(entry.suffix).png")
        )
    }
}

private func renderOffscreenAreaSelection(
    size: CGSize,
    appearance: NSAppearance.Name,
    selection: CGRect = CGRect(x: 150, y: 120, width: 520, height: 292.5),
    menuBarHeight: Double? = nil,
    to url: URL
) throws {
    let app = NSApplication.shared
    _ = app
    let nsAppearance = NSAppearance(named: appearance)
    let isDark = appearance == .darkAqua
    let colorScheme: ColorScheme = isDark ? .dark : .light

    let container = NSView(frame: CGRect(origin: .zero, size: size))
    container.appearance = nsAppearance

    // Realistic desktop + app window backdrop so the cutout, 45% dim, vignette, and handles stand out clearly.
    let backdropView = ZStack {
        LinearGradient(
            colors: isDark
                ? [Color(red: 0.11, green: 0.14, blue: 0.22), Color(red: 0.2, green: 0.15, blue: 0.27)]
                : [Color(red: 0.76, green: 0.85, blue: 0.95), Color(red: 0.9, green: 0.85, blue: 0.92)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        RoundedRectangle(cornerRadius: 12)
            .fill(isDark ? Color(white: 0.15) : Color(white: 0.98))
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Circle().fill(.red.opacity(0.85)).frame(width: 10, height: 10)
                        Circle().fill(.yellow.opacity(0.85)).frame(width: 10, height: 10)
                        Circle().fill(.green.opacity(0.85)).frame(width: 10, height: 10)
                    }
                    RoundedRectangle(cornerRadius: 6).fill(.secondary.opacity(0.22)).frame(width: 240, height: 14)
                    RoundedRectangle(cornerRadius: 6).fill(.secondary.opacity(0.14)).frame(width: 380, height: 10)
                    RoundedRectangle(cornerRadius: 6).fill(.secondary.opacity(0.14)).frame(width: 320, height: 10)
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.24)).frame(width: 180, height: 96)
                        RoundedRectangle(cornerRadius: 8).fill(.secondary.opacity(0.14)).frame(width: 180, height: 96)
                    }
                    .padding(.top, 8)
                }
                .padding(18)
            }
            .frame(width: 540, height: 280)
            .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
    }
    .frame(width: size.width, height: size.height)
    .environment(\.colorScheme, colorScheme)

    let backdropHost = NSHostingView(rootView: backdropView)
    backdropHost.frame = container.bounds
    backdropHost.appearance = nsAppearance
    container.addSubview(backdropHost)

    // Mock menu bar strip with a clock, so the size pill's clearance from it is visible.
    var visibleBounds: CGRect?
    if let menuBarHeight {
        let menuBar = HStack {
            Text("Finder").fontWeight(.semibold)
            Text("File")
            Text("Edit")
            Spacer()
            Text("Thu 11 Dec  9:41")
        }
        .font(.system(size: 13))
        .foregroundStyle(.primary)
        .padding(.horizontal, 14)
        .frame(width: size.width, height: menuBarHeight)
        .background(.bar)
        .environment(\.colorScheme, colorScheme)
        let menuBarHost = NSHostingView(rootView: menuBar)
        menuBarHost.frame = CGRect(x: 0, y: size.height - menuBarHeight, width: size.width, height: menuBarHeight)
        menuBarHost.appearance = nsAppearance
        container.addSubview(menuBarHost)
        visibleBounds = CGRect(x: 0, y: 0, width: size.width, height: size.height - menuBarHeight)
    }

    let canvas = RecordingAreaCanvasView(
        frame: container.bounds,
        scaleFactor: 2.0,
        showsHint: true,
        hasLastArea: true,
        visibleBounds: visibleBounds,
        initialSelection: selection,
        forceMaterialForOffscreen: true
    )
    canvas.model.aspectPreset = .widescreen16x9
    canvas.appearance = nsAppearance
    container.addSubview(canvas)

    container.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date.now.addingTimeInterval(0.05))
    canvas.needsLayout = true
    container.layoutSubtreeIfNeeded()

    guard let rep = container.bitmapImageRepForCachingDisplay(in: container.bounds) else {
        throw NSError(domain: "OffscreenRender", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not create bitmap rep"])
    }
    nsAppearance?.performAsCurrentDrawingAppearance {
        container.cacheDisplay(in: container.bounds, to: rep)
    }
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "OffscreenRender", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not encode PNG"])
    }
    try pngData.write(to: url, options: .atomic)
}

private final class CleanRecordingsStubSession: RecordingSession {
    let outputURL: URL
    var stopCount = 0
    var switchedMicrophoneDeviceIDs: [String?] = []
    var startHostTime: Double?

    init(outputURL: URL) {
        self.outputURL = outputURL
    }

    func start() async throws {
        try Data("clean-recording-frames".utf8).write(to: outputURL)
        startHostTime = RecordingTimelineClock.currentHostTimeSeconds()
    }

    func stop() async -> RecordingSessionStopResult {
        stopCount += 1
        return RecordingSessionStopResult(timing: .init(
            firstVideoFramePTS: nil,
            fallbackStartHostTime: startHostTime,
            lastVideoFramePTS: nil,
            recordedDuration: 1.5
        ))
    }

    func switchMicrophone(deviceID: String?) async throws {
        switchedMicrophoneDeviceIDs.append(deviceID)
    }
}

private func testCleanRecordingsIssue49(screenshotDir: URL?) async throws {
    print("Running testCleanRecordingsIssue49...")

    // 1. Default preferences
    check(AppPreferences.defaultRecordingHideNotifications == true, "#49: hide notifications defaults to on")
    check(AppPreferences.defaultRecordingHideDesktopIcons == false, "#49: hide desktop icons defaults to off")

    // 2. Capture-filter construction (screen & area display filters)
    do {
        let ownPID: pid_t = 1001
        let ncPID: pid_t = 2002
        let finderPID: pid_t = 3003
        let safariPID: pid_t = 4004

        let apps: [RecordingCaptureAppDescriptor] = [
            .init(processID: ownPID, bundleIdentifier: "com.choiruladamm.macsnap"),
            .init(processID: ncPID, bundleIdentifier: RecordingCaptureFilterPlanner.notificationCenterBundleID),
            .init(processID: finderPID, bundleIdentifier: RecordingCaptureFilterPlanner.finderBundleID),
            .init(processID: safariPID, bundleIdentifier: "com.apple.Safari"),
        ]
        let windows: [RecordingCaptureWindowDescriptor] = [
            .init(
                windowID: 10,
                ownerProcessID: ncPID,
                ownerBundleIdentifier: RecordingCaptureFilterPlanner.notificationCenterBundleID,
                windowLayer: 23,
                title: "Notification Center"
            ),
            .init(
                windowID: 20,
                ownerProcessID: finderPID,
                ownerBundleIdentifier: RecordingCaptureFilterPlanner.finderBundleID,
                windowLayer: RecordingCaptureFilterPlanner.desktopIconWindowLevel,
                title: ""
            ),
            .init(
                windowID: 21,
                ownerProcessID: finderPID,
                ownerBundleIdentifier: RecordingCaptureFilterPlanner.finderBundleID,
                windowLayer: RecordingCaptureFilterPlanner.normalWindowLevel,
                title: "Downloads"
            ),
            .init(
                windowID: 40,
                ownerProcessID: ownPID,
                ownerBundleIdentifier: "com.choiruladamm.macsnap",
                windowLayer: RecordingCaptureFilterPlanner.normalWindowLevel,
                title: "Library"
            ),
            .init(
                windowID: 41,
                ownerProcessID: ownPID,
                ownerBundleIdentifier: "com.choiruladamm.macsnap",
                windowLayer: Int(CGWindowLevelForKey(.floatingWindow)),
                title: ""
            ),
            .init(
                windowID: 30,
                ownerProcessID: safariPID,
                ownerBundleIdentifier: "com.apple.Safari",
                windowLayer: RecordingCaptureFilterPlanner.normalWindowLevel,
                title: "Apple"
            ),
        ]

        // Both screen and area modes share RecordingCaptureFilterPlanner.select; verify every toggle combination.
        for mode in [RecordingSourceMode.screen, .area] {
            let defaultSel = RecordingCaptureFilterPlanner.select(
                applications: apps,
                windows: windows,
                ownProcessID: ownPID,
                options: RecordingCaptureFilterOptions(hideNotifications: true, hideDesktopIcons: false)
            )
            check(defaultSel.excludesOwnApplication, "#49 (\(mode.rawValue)): excludesOwnApplication is true")
            check(defaultSel.excludedApplicationProcessIDs == [ownPID, ncPID], "#49 (\(mode.rawValue)): default excludes MacSnap and Notification Center")
            check(defaultSel.exceptedWindowIDs == [40], "#49 (\(mode.rawValue)): desktop icons not excluded when disabled; MacSnap Library window (normal level) stays recordable, floating chrome (41) stays hidden")

            let bothEnabled = RecordingCaptureFilterPlanner.select(
                applications: apps,
                windows: windows,
                ownProcessID: ownPID,
                options: RecordingCaptureFilterOptions(hideNotifications: true, hideDesktopIcons: true)
            )
            check(bothEnabled.excludesOwnApplication, "#49 (\(mode.rawValue)): MacSnap remains excluded with both enabled")
            check(bothEnabled.excludedApplicationProcessIDs == [ownPID, ncPID], "#49 (\(mode.rawValue)): Finder is NOT excluded as an app when hiding desktop icons")
            check(bothEnabled.exceptedWindowIDs == [40, 20], "#49 (\(mode.rawValue)): only Finder desktop icon window is excluded; normal Finder window (21) stays visible")

            let desktopOnly = RecordingCaptureFilterPlanner.select(
                applications: apps,
                windows: windows,
                ownProcessID: ownPID,
                options: RecordingCaptureFilterOptions(hideNotifications: false, hideDesktopIcons: true)
            )
            check(desktopOnly.excludedApplicationProcessIDs == [ownPID], "#49 (\(mode.rawValue)): Notification Center not excluded when disabled")
            check(desktopOnly.exceptedWindowIDs == [40, 20], "#49 (\(mode.rawValue)): desktop icons excluded independently of notifications")

            let neither = RecordingCaptureFilterPlanner.select(
                applications: apps,
                windows: windows,
                ownProcessID: ownPID,
                options: RecordingCaptureFilterOptions(hideNotifications: false, hideDesktopIcons: false)
            )
            check(neither.excludesOwnApplication, "#49 (\(mode.rawValue)): MacSnap stays excluded when both toggles are off")
            check(neither.excludedApplicationProcessIDs == [ownPID], "#49 (\(mode.rawValue)): only MacSnap excluded when both toggles are off")
            check(neither.exceptedWindowIDs == [40], "#49 (\(mode.rawValue)): only MacSnap's own normal window is excepted when both toggles are off")
        }

        let missingSelf = RecordingCaptureFilterPlanner.select(
            applications: apps.filter { $0.processID != ownPID },
            windows: windows,
            ownProcessID: ownPID,
            options: RecordingCaptureFilterOptions(hideNotifications: true, hideDesktopIcons: true)
        )
        check(!missingSelf.excludesOwnApplication, "#49: excludesOwnApplication is false when own app is absent")
        check(missingSelf.excludedApplicationProcessIDs == [ncPID], "#49: Notification Center still excluded even if own app missing")
        check(missingSelf.exceptedWindowIDs == [20], "own windows are not excepted when own app is not excluded (that would hide them)")
    }

    // 3. Area border geometry (outset, edge clamping, AppKit & SwiftUI cutout coordinates)
    do {
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let centeredArea = CGRect(x: 200, y: 150, width: 640, height: 360)
        let panel = RecordingAreaBorderGeometry.panelFrame(forAreaAppKit: centeredArea, inDisplayFrame: display, outset: 14)
        check(panel == CGRect(x: 186, y: 136, width: 668, height: 388), "#49: centered area border panel expands by outset on all sides")
        let appKitCutout = RecordingAreaBorderGeometry.cutoutRect(forAreaAppKit: centeredArea, inPanelFrame: panel)
        check(appKitCutout == CGRect(x: 14, y: 14, width: 640, height: 360), "#49: centered AppKit cutout has equal insets")
        let swiftUICutout = RecordingAreaBorderGeometry.swiftUICutoutRect(forAreaAppKit: centeredArea, inPanelFrame: panel)
        check(swiftUICutout == CGRect(x: 14, y: 14, width: 640, height: 360), "#49: centered SwiftUI cutout matches AppKit")

        // Area touching top-left display edges clamps panel to display and keeps SwiftUI top inset at 0.
        let topLeftArea = CGRect(x: 0, y: 700, width: 400, height: 200)
        let clampedPanel = RecordingAreaBorderGeometry.panelFrame(forAreaAppKit: topLeftArea, inDisplayFrame: display, outset: 14)
        check(clampedPanel == CGRect(x: 0, y: 686, width: 414, height: 214), "#49: area border panel clamps to display edges")
        let clampedSwiftUI = RecordingAreaBorderGeometry.swiftUICutoutRect(forAreaAppKit: topLeftArea, inPanelFrame: clampedPanel)
        check(clampedSwiftUI == CGRect(x: 0, y: 0, width: 400, height: 200), "#49: top-clamped SwiftUI cutout starts at y=0 with bottom outset below")

        // Pixel verification: bright RecordingAreaBorderView must paint outside cutout and leave interior transparent.
        let renderSize = CGSize(width: 240, height: 160)
        let cutout = CGRect(x: 20, y: 20, width: 200, height: 120)
        let hostingView = NSHostingView(rootView: RecordingAreaBorderView(cutoutRect: cutout, isDimmed: false)
            .frame(width: renderSize.width, height: renderSize.height))
        hostingView.frame = CGRect(origin: .zero, size: renderSize)
        hostingView.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        hostingView.layoutSubtreeIfNeeded()
        if let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) {
            hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
            let scaleX = Double(rep.pixelsWide) / Double(renderSize.width)
            let scaleY = Double(rep.pixelsHigh) / Double(renderSize.height)
            let centerColor = rep.colorAt(
                x: Int((120.0 * scaleX).rounded()),
                y: Int((80.0 * scaleY).rounded())
            )
            let innerEdgeColor = rep.colorAt(
                x: Int((21.5 * scaleX).rounded()),
                y: Int((21.5 * scaleY).rounded())
            )
            let outerEdgeColor = rep.colorAt(
                x: Int((19.0 * scaleX).rounded()),
                y: Int((80.0 * scaleY).rounded())
            )
            check((centerColor?.alphaComponent ?? 1) < 0.01, "#49: area border interior center has zero alpha")
            check((innerEdgeColor?.alphaComponent ?? 1) < 0.01, "#49: area border interior near edge has zero alpha")
            check((outerEdgeColor?.alphaComponent ?? 0) > 0.2, "#49: area border paints visible stroke outside cutout")
        }
    }

    // 4. Pure disk-space thresholds and probe URL resolution
    do {
        check(RecordingDiskSpacePolicy.evaluate(availableBytes: nil) == .sufficient, "#49: nil disk capacity is sufficient")
        check(RecordingDiskSpacePolicy.evaluate(availableBytes: 5_000_000_000) == .sufficient, "#49: 5 GB is sufficient")
        check(RecordingDiskSpacePolicy.evaluate(availableBytes: 2_000_000_000) == .sufficient, "#49: exact 2 GB boundary is sufficient")
        let justUnder2GB = RecordingDiskSpacePolicy.evaluate(availableBytes: 1_999_999_999)
        check(justUnder2GB == .low(availableBytes: 1_999_999_999), "#49: just under 2 GB triggers low warning")
        check(justUnder2GB.showsWarning && !justUnder2GB.shouldStopRecording, "#49: low status warns without stopping")

        let exact500MB = RecordingDiskSpacePolicy.evaluate(availableBytes: 500_000_000)
        check(exact500MB == .low(availableBytes: 500_000_000), "#49: exact 500 MB boundary stays in low warning")
        check(exact500MB.showsWarning && !exact500MB.shouldStopRecording, "#49: exact 500 MB does not force stop")

        let under500MB = RecordingDiskSpacePolicy.evaluate(availableBytes: 499_999_999)
        check(under500MB == .critical(availableBytes: 499_999_999), "#49: under 500 MB triggers critical stop")
        check(under500MB.showsWarning && under500MB.shouldStopRecording, "#49: critical status both warns and stops recording")

        let zeroBytes = RecordingDiskSpacePolicy.evaluate(availableBytes: 0)
        check(zeroBytes == .critical(availableBytes: 0), "#49: 0 bytes is critical")
        let negativeBytes = RecordingDiskSpacePolicy.evaluate(availableBytes: -1024)
        check(negativeBytes == .critical(availableBytes: 0), "#49: negative byte values clamp to 0 critical")

        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appending(path: "macsnap-disk-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }
        let nonexistentChild = tempRoot.appending(path: "nested/missing", directoryHint: .isDirectory)
        let probed = RecordingDiskSpacePolicy.existingProbeURL(for: nonexistentChild)
        check(probed.resolvingSymlinksInPath() == tempRoot.resolvingSymlinksInPath(), "#49: existingProbeURL walks up to existing ancestor")
        check(!fm.fileExists(atPath: nonexistentChild.path(percentEncoded: false)), "#49: disk probe never creates nonexistent save folder")

        // Toolbar session model surfaces pre-start low-disk warning.
        var simulatedFreeBytes: Int64? = 1_250_000_000
        let toolbarModel = RecordingToolbarSessionModel(
            authorizationStatusProvider: { .authorized },
            devicesProvider: { [] },
            diskSpaceProvider: { simulatedFreeBytes },
            meterUpdater: { _, _, _ in },
            meterStopper: {}
        )
        check(toolbarModel.diskSpaceStatus == .low(availableBytes: 1_250_000_000), "#49: toolbar warns when free space < 2 GB")
        simulatedFreeBytes = 4_000_000_000
        toolbarModel.refreshDiskSpace()
        check(toolbarModel.diskSpaceStatus == .sufficient, "#49: toolbar clears low-disk warning when space recovers")
    }

    // 5. Pure silence detector & mic warning state machine
    do {
        var detector = RecordingMicSilenceDetector()
        check(!detector.ingest(level: 0.0, at: 10.0), "#49: silence starts at t=10")
        check(!detector.ingest(level: 0.01, at: 14.99), "#49: below threshold for 4.99s does not warn yet")
        check(detector.ingest(level: 0.019, at: 15.0), "#49: below threshold for 5.0s triggers warning")
        check(detector.ingest(level: 0.02, at: 15.1), "#49: single sample at threshold does not clear warning immediately (hysteresis)")
        check(detector.ingest(level: 0.05, at: 16.05), "#49: 0.95s above threshold still keeps warning active")
        check(!detector.ingest(level: 0.02, at: 16.1), "#49: sustained 1.0s above threshold clears silence warning")
        check(!detector.ingest(level: 0.0, at: 16.2), "#49: new silence starts fresh")
        check(!detector.ingest(level: 0.0, at: 21.1), "#49: new silence at 4.9s still not silent")
        check(detector.ingest(level: 0.0, at: 21.2), "#49: new silence at 5.0s triggers again")
        check(detector.ingest(level: .nan, at: 21.5), "#49: NaN sample treated as silent")
        detector.reset()
        check(!detector.isSilent && detector.silenceStartedAt == nil && detector.recoveryStartedAt == nil, "#49: reset clears silence state")

        var warning = RecordingMicWarningState()
        warning.start(activeDeviceID: "mic-a")
        check(!warning.isWarningActive, "#49: mic warning starts clear")

        // Silence for 5 s triggers warning; pause resets accumulation.
        warning.ingestLevel(0.0, at: 0.0)
        warning.ingestLevel(0.0, at: 3.0)
        warning.pause()
        warning.ingestLevel(0.0, at: 20.0)
        check(!warning.isWarningActive, "#49: paused recording does not accumulate silence")
        warning.resume()
        warning.ingestLevel(0.0, at: 21.0)
        warning.ingestLevel(0.0, at: 25.9)
        check(!warning.isWarningActive, "#49: resumed recording needs fresh 5s of silence")
        warning.ingestLevel(0.0, at: 26.0)
        check(warning.isWarningActive, "#49: 5s of silence after resume triggers warning")
        warning.ingestLevel(0.25, at: 26.2)
        check(warning.isWarningActive, "#49: single speech sample does not clear silence warning immediately")
        warning.ingestLevel(0.25, at: 27.2)
        check(!warning.isWarningActive, "#49: sustained speech for 1s clears silence warning")

        // Disconnecting unrelated mic does not trigger warning; disconnecting active mic does immediately.
        warning.handleDeviceListChanged(availableDeviceIDs: ["mic-a"], disconnectedDeviceID: "mic-other")
        check(!warning.isWarningActive, "#49: unrelated mic disconnect does not warn")
        warning.handleDeviceListChanged(availableDeviceIDs: ["mic-b"], disconnectedDeviceID: "mic-a")
        check(warning.isWarningActive && warning.isDisconnected, "#49: active mic disconnect triggers warning immediately")

        // Switching to another mic clears disconnect warning immediately.
        warning.selectDevice("mic-b")
        check(!warning.isWarningActive && !warning.isDisconnected, "#49: selecting replacement mic clears warning")

        // Muting active mic triggers warning immediately.
        warning.handleMuteChanged(isMuted: true)
        check(warning.isWarningActive, "#49: muted mic triggers warning immediately")
        warning.handleMuteChanged(isMuted: false)
        check(!warning.isWarningActive, "#49: unmuting clears mute warning")
    }

    // 6. Coordinator integration: area border lifecycle, mic silence/disconnect/switch, and low-disk pre-start + safe stop
    do {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appending(path: "macsnap-issue49-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        var sessions: [CleanRecordingsStubSession] = []
        var notifications: [(String, String)] = []
        var presentedPostStop: [URL] = []
        var areaBorderShows = 0
        var areaBorderDims = 0
        var areaBorderHides = 0
        var monitorStartedDeviceIDs: [String?] = []
        var monitorStopCount = 0
        var savedMicID: String? = "mic-1"
        var connectedMics = [
            RecordingAudioInputDevice(id: "mic-1", name: "USB Microphone", isDefault: true),
            RecordingAudioInputDevice(id: "mic-2", name: "MacBook Pro Microphone", isDefault: false),
        ]
        let freeSpaceLock = Mutex<Int64?>(1_500_000_000) // Start at 1.5 GB (< 2 GB pre-start warning)

        var deps = RecordingCoordinator.Dependencies(
            hasScreenPermission: { true },
            requestScreenPermission: {},
            selectTarget: { mode in
                makeStubTarget(mode: mode)
            },
            recordSystemAudio: { false },
            recordMicrophone: { true },
            requestMicrophoneAccess: { true },
            countdownDuration: { .off },
            recordingFrameRate: { .fps30 },
            showCaptureNotification: { false },
            prepareSaveFolder: { tempDir },
            makeSession: { _, outputURL, _, _, _, _ in
                let session = CleanRecordingsStubSession(outputURL: outputURL)
                sessions.append(session)
                return session
            },
            startEventMonitor: { _, _, _ in
                .init(stop: {}, isKeyTimingEnabled: { false })
            },
            postNotification: { title, body in
                notifications.append((title, body))
            }
        )
        deps.presentPostStop = { url, _, _ in presentedPostStop.append(url) }
        deps.showAreaBorder = { _ in areaBorderShows += 1 }
        deps.beginAreaBorderDimming = { areaBorderDims += 1 }
        deps.hideAreaBorder = { areaBorderHides += 1 }
        deps.availableDiskSpaceBytes = { _ in freeSpaceLock.withLock { $0 } }
        deps.diskSpacePollInterval = .milliseconds(30)
        deps.availableMicrophones = { connectedMics }
        deps.selectedMicrophoneDeviceID = { savedMicID }
        deps.setSelectedMicrophoneDeviceID = { savedMicID = $0 }
        deps.startMicrophoneLevelMonitoring = { deviceID, _ in
            monitorStartedDeviceIDs.append(deviceID)
            return { monitorStopCount += 1 }
        }

        let coordinator = RecordingCoordinator(dependencies: deps)
        await coordinator.start(.area)

        check(coordinator.state.isRecording, "#49: area recording starts")
        check(areaBorderShows == 1 && areaBorderDims == 1 && areaBorderHides == 0, "#49: area border shown and dimming scheduled for area recording")
        check(coordinator.diskSpaceStatus == .low(availableBytes: 1_500_000_000), "#49: HUD receives pre-start low disk warning under 2 GB")
        check(!coordinator.showsMicrophoneWarning, "#49: mic warning starts inactive with connected mic")

        // Simulate 5 s of silence -> warning appears, then sustained 1 s speech clears it (hysteresis).
        coordinator.handleMicrophoneLevelSample(0.0, at: 100.0)
        coordinator.handleMicrophoneLevelSample(0.0, at: 104.9)
        check(!coordinator.showsMicrophoneWarning, "#49: coordinator does not warn before 5s silence")
        coordinator.handleMicrophoneLevelSample(0.0, at: 105.0)
        check(coordinator.showsMicrophoneWarning, "#49: coordinator warns after 5s silence")
        coordinator.handleMicrophoneLevelSample(0.3, at: 105.2)
        check(coordinator.showsMicrophoneWarning, "#49: coordinator keeps silence warning on a single sample")
        coordinator.handleMicrophoneLevelSample(0.3, at: 106.2)
        check(!coordinator.showsMicrophoneWarning, "#49: coordinator clears silence warning after 1s of input")

        // Simulate active mic disconnect mid-recording -> warning appears, recording continues!
        connectedMics = [RecordingAudioInputDevice(id: "mic-2", name: "MacBook Pro Microphone", isDefault: true)]
        coordinator.handleMicrophoneDeviceListChanged(disconnectedDeviceID: "mic-1")
        check(coordinator.showsMicrophoneWarning, "#49: mic disconnect mid-recording triggers HUD warning")
        check(coordinator.state.isRecording, "#49: recording continues after mic disconnect")

        // Switch microphone mid-recording -> clears warning, updates stream & saved preference.
        await coordinator.selectMicrophoneDevice("mic-2")
        check(!coordinator.showsMicrophoneWarning, "#49: switching mic clears HUD warning")
        check(savedMicID == "mic-2", "#49: switching mic persists chosen device ID")
        check(sessions.first?.switchedMicrophoneDeviceIDs == ["mic-2"], "#49: live session switches microphone device")
        check(monitorStartedDeviceIDs.last == "mic-2", "#49: level monitor restarts on newly chosen mic")
        check(coordinator.state.isRecording, "#49: recording still running after mic switch")

        // Drop free space below 500 MB during recording -> safe stop, file kept, notification posted!
        freeSpaceLock.withLock { $0 = 420_000_000 }
        let deadline = ContinuousClock.now + .seconds(2)
        while !coordinator.state.isIdle && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        check(coordinator.state.isIdle, "#49: dropping below 500 MB stops recording safely")
        check(areaBorderHides == 1, "#49: area border hides when recording stops")
        check(monitorStopCount >= 2, "#49: microphone monitoring cleans up on stop")
        check(sessions.first?.stopCount == 1, "#49: session finalized cleanly on low-disk stop")
        if let savedURL = sessions.first?.outputURL {
            check(fm.fileExists(atPath: savedURL.path(percentEncoded: false)), "#49: low-disk stop keeps recorded video file")
            let sidecarURL = RecordingFileNaming.eventsSidecarURL(for: savedURL)
            check(fm.fileExists(atPath: sidecarURL.path(percentEncoded: false)), "#49: low-disk stop writes events sidecar")
            check(presentedPostStop == [savedURL], "#49: low-disk stop presents post-stop card for saved file")
            let lowDiskNote = notifications.first { $0.0 == "Recording stopped — low disk space" }
            check(lowDiskNote != nil, "#49: low-disk stop posts explanatory notification")
            check(lowDiskNote?.1.contains("500 MB") == true && lowDiskNote?.1.contains(savedURL.lastPathComponent) == true, "#49: low-disk notification names 500 MB threshold and saved file")
        }

        // Screen mode must NOT show the area border.
        freeSpaceLock.withLock { $0 = 10_000_000_000 }
        await coordinator.start(.screen)
        check(areaBorderShows == 1, "#49: screen recording does not show area border")
        await coordinator.stop()
    }

    // 7. Offscreen screenshots (Light & Dark) for PR #49
    if let dir = screenshotDir {
        try saveCleanRecordingsScreenshots(to: dir)
    }
}

private func saveCleanRecordingsScreenshots(to dir: URL) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let appearances: [(suffix: String, appearance: NSAppearance.Name)] = [
        ("light", .aqua),
        ("dark", .darkAqua),
    ]
    let sampleDevices = [
        RecordingAudioInputDevice(id: "built-in", name: "MacBook Pro Microphone", isDefault: true),
        RecordingAudioInputDevice(id: "usb-mic", name: "Studio USB Mic", isDefault: false),
    ]

    for entry in appearances {
        let isDark = entry.appearance == .darkAqua
        let backdrop = LinearGradient(
            colors: isDark
                ? [Color(white: 0.14), Color(white: 0.21)]
                : [Color(white: 0.87), Color(white: 0.94)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )

        // Simulated desktop document window so the area border's outer-only glow is unmistakable.
        let areaScene: (Bool) -> AnyView = { isDimmed in
            let sceneSize = CGSize(width: 640, height: 380)
            let cutout = CGRect(x: 76, y: 86, width: 488, height: 244)
            return AnyView(
                ZStack(alignment: .topLeading) {
                    backdrop
                    // Mock app window straddling the recorded area
                    RoundedRectangle(cornerRadius: 12)
                        .fill(isDark ? Color(white: 0.17) : Color(white: 0.98))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(.separator, lineWidth: 1)
                        }
                        .overlay(alignment: .topLeading) {
                            VStack(alignment: .leading, spacing: 14) {
                                HStack(spacing: 7) {
                                    Circle().fill(.red.opacity(0.85)).frame(width: 10, height: 10)
                                    Circle().fill(.yellow.opacity(0.85)).frame(width: 10, height: 10)
                                    Circle().fill(.green.opacity(0.85)).frame(width: 10, height: 10)
                                    Spacer()
                                    Text("Design Review Notes")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                }
                                Divider()
                                VStack(alignment: .leading, spacing: 10) {
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(.primary.opacity(0.14))
                                        .frame(width: 240, height: 14)
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(.primary.opacity(0.09))
                                        .frame(width: 390, height: 11)
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(.primary.opacity(0.09))
                                        .frame(width: 340, height: 11)
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(.tint.opacity(0.14))
                                        .frame(width: 410, height: 110)
                                        .overlay(alignment: .leading) {
                                            VStack(alignment: .leading, spacing: 6) {
                                                Text("Recorded Area")
                                                    .font(.headline)
                                                    .foregroundStyle(.primary)
                                                Text("Glow stays strictly outside the capture frame")
                                                    .font(.subheadline)
                                                    .foregroundStyle(.secondary)
                                            }
                                            .padding(16)
                                        }
                                }
                            }
                            .padding(16)
                        }
                        .frame(width: 520, height: 308)
                        .offset(x: 60, y: 36)
                        .shadow(color: .black.opacity(0.22), radius: 14, y: 6)

                    RecordingAreaBorderView(cutoutRect: cutout, isDimmed: isDimmed)
                        .frame(width: sceneSize.width, height: sceneSize.height)
                }
            )
        }

        // 1. Area border (bright)
        try renderOffscreenView(
            areaScene(false),
            size: CGSize(width: 640, height: 380),
            appearance: entry.appearance,
            to: dir.appending(path: "area-border-bright-\(entry.suffix).png")
        )

        // 2. Area border (dimmed hairline after 3 s)
        try renderOffscreenView(
            areaScene(true),
            size: CGSize(width: 640, height: 380),
            appearance: entry.appearance,
            to: dir.appending(path: "area-border-dimmed-\(entry.suffix).png")
        )

        // 3. HUD with microphone warning ("No microphone input" + Switch Mic)
        let hudMicWarning = ZStack {
            backdrop
            RecordingHUDView(
                status: .recording,
                elapsedTime: "0:18",
                stopShortcut: "⌥⇧X",
                hideShortcut: "⌥⇧H",
                showsMicrophoneWarning: true,
                availableMicrophones: sampleDevices,
                selectedMicrophoneDeviceID: "usb-mic"
            )
            .environment(\.recordingSurfaceUsesMaterial, true)
            .shadow(color: .black.opacity(0.22), radius: 14, y: 5)
        }
        try renderOffscreenView(
            hudMicWarning,
            size: CGSize(width: 440, height: 132),
            appearance: entry.appearance,
            to: dir.appending(path: "hud-mic-warning-\(entry.suffix).png")
        )

        // 4. Toolbar with low disk space warning (< 2 GB)
        let toolbarLowDiskState = RecordingToolbarState(
            mode: .area,
            isMicrophoneEnabled: true,
            microphoneAvailability: .available,
            microphoneLevel: 0.45,
            selectedMicrophoneDeviceID: "built-in",
            availableMicrophones: sampleDevices,
            isSystemAudioEnabled: true,
            countdownDuration: .three,
            zoomStyle: .follow,
            showRecordingControls: true,
            hideNotifications: true,
            hideDesktopIcons: false,
            diskSpaceStatus: .low(availableBytes: 1_400_000_000)
        )
        let toolbarLowDisk = ZStack {
            backdrop
            RecordingToolbarView(state: toolbarLowDiskState)
                .environment(\.recordingSurfaceUsesMaterial, true)
                .shadow(color: .black.opacity(0.22), radius: 14, y: 5)
        }
        try renderOffscreenView(
            toolbarLowDisk,
            size: CGSize(width: 740, height: 136),
            appearance: entry.appearance,
            to: dir.appending(path: "toolbar-low-disk-\(entry.suffix).png")
        )

        // 5. HUD with low disk space warning (< 2 GB)
        let hudLowDisk = ZStack {
            backdrop
            RecordingHUDView(
                status: .recording,
                elapsedTime: "1:04",
                stopShortcut: "⌥⇧X",
                hideShortcut: "⌥⇧H",
                diskSpaceStatus: .low(availableBytes: 1_400_000_000)
            )
            .environment(\.recordingSurfaceUsesMaterial, true)
            .shadow(color: .black.opacity(0.22), radius: 14, y: 5)
        }
        try renderOffscreenView(
            hudLowDisk,
            size: CGSize(width: 440, height: 132),
            appearance: entry.appearance,
            to: dir.appending(path: "hud-low-disk-\(entry.suffix).png")
        )
    }
}

// MARK: - #49 Review Extras & UI-8 Keyboard Shortcut Overlay (#51)

private func testIssue49ReviewExtras() async throws {
    print("Running testIssue49ReviewExtras...")

    // 1. RecordingCaptureFilterPlanner.isFinderDesktopWindow compares strictly against desktopIconWindowLevel.
    do {
        let desktopIconWin = RecordingCaptureWindowDescriptor(
            windowID: 1,
            ownerProcessID: 300,
            ownerBundleIdentifier: RecordingCaptureFilterPlanner.finderBundleID,
            windowLayer: RecordingCaptureFilterPlanner.desktopIconWindowLevel,
            title: ""
        )
        let belowNormalFinderWin = RecordingCaptureWindowDescriptor(
            windowID: 2,
            ownerProcessID: 300,
            ownerBundleIdentifier: RecordingCaptureFilterPlanner.finderBundleID,
            windowLayer: RecordingCaptureFilterPlanner.normalWindowLevel - 1,
            title: "Finder Helper"
        )
        let normalFinderWin = RecordingCaptureWindowDescriptor(
            windowID: 3,
            ownerProcessID: 300,
            ownerBundleIdentifier: RecordingCaptureFilterPlanner.finderBundleID,
            windowLayer: RecordingCaptureFilterPlanner.normalWindowLevel,
            title: "Documents"
        )
        let nonFinderDesktopWin = RecordingCaptureWindowDescriptor(
            windowID: 4,
            ownerProcessID: 400,
            ownerBundleIdentifier: "com.apple.dock",
            windowLayer: RecordingCaptureFilterPlanner.desktopIconWindowLevel,
            title: ""
        )

        check(RecordingCaptureFilterPlanner.isFinderDesktopWindow(desktopIconWin), "#49 review: Finder desktopIconWindowLevel matches")
        check(!RecordingCaptureFilterPlanner.isFinderDesktopWindow(belowNormalFinderWin), "#49 review: Finder window at normalWindowLevel - 1 does not match desktopIconWindowLevel")
        check(!RecordingCaptureFilterPlanner.isFinderDesktopWindow(normalFinderWin), "#49 review: normal Finder window does not match")
        check(!RecordingCaptureFilterPlanner.isFinderDesktopWindow(nonFinderDesktopWin), "#49 review: non-Finder window at desktopIconWindowLevel does not match")
    }

    // 2. Mic silence hysteresis: brief spikes above threshold do not clear warning; 1s sustained audio does.
    do {
        var warning = RecordingMicWarningState()
        warning.start(activeDeviceID: "mic-1")
        warning.ingestLevel(0.0, at: 0.0)
        warning.ingestLevel(0.0, at: 5.0)
        check(warning.isWarningActive, "#49 review: 5s silence activates warning")

        // Brief spike for 0.6s followed by silence resets recovery timer.
        warning.ingestLevel(0.4, at: 5.1)
        warning.ingestLevel(0.4, at: 5.7)
        check(warning.isWarningActive, "#49 review: 0.6s above threshold keeps warning active")
        warning.ingestLevel(0.0, at: 5.8)
        warning.ingestLevel(0.4, at: 6.0)
        warning.ingestLevel(0.4, at: 6.9)
        check(warning.isWarningActive, "#49 review: 0.9s after dip still keeps warning active")
        warning.ingestLevel(0.4, at: 7.0)
        check(!warning.isWarningActive, "#49 review: 1.0s continuous audio clears silence warning")
    }

    // 3. Pre-start critical disk space (< 500 MB) refuses to start instead of starting and stopping after ~5s.
    do {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appending(path: "macsnap-issue49-disk-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        var sessionCreated = 0
        var selectTargetCalls = 0
        var notifications: [(String, String)] = []
        let freeBytes = Mutex<Int64?>(320_000_000) // 320 MB < 500 MB

        var deps = RecordingCoordinator.Dependencies(
            hasScreenPermission: { true },
            requestScreenPermission: {},
            selectTarget: { mode in
                selectTargetCalls += 1
                return makeStubTarget(mode: mode)
            },
            recordSystemAudio: { false },
            recordMicrophone: { false },
            requestMicrophoneAccess: { false },
            countdownDuration: { .off },
            recordingFrameRate: { .fps30 },
            showCaptureNotification: { false },
            prepareSaveFolder: { tempDir },
            makeSession: { _, outputURL, _, _, _, _ in
                sessionCreated += 1
                return CleanRecordingsStubSession(outputURL: outputURL)
            },
            startEventMonitor: { _, _, _ in .init(stop: {}, isKeyTimingEnabled: { false }) },
            postNotification: { title, body in notifications.append((title, body)) }
        )
        deps.availableDiskSpaceBytes = { _ in freeBytes.withLock { $0 } }
        deps.probeSaveFolderURL = { tempDir }

        let coordinator = RecordingCoordinator(dependencies: deps)
        await coordinator.start(.screen)

        check(coordinator.state.isIdle, "#49 review: critical disk space (< 500 MB) keeps coordinator idle")
        check(sessionCreated == 0, "#49 review: critical disk space never starts a recording session")
        check(selectTargetCalls == 0, "#49 review: pre-start disk check refuses before target selection")
        check(notifications.contains { $0.0 == "Not enough disk space" && $0.1.contains("500 MB") }, "#49 review: critical pre-start posts disk warning notification")

        // Also test when space drops below 500 MB during target selection (guarded in beginRecording ~770).
        notifications.removeAll()
        freeBytes.withLock { $0 = 1_500_000_000 }
        deps.selectTarget = { mode in
            freeBytes.withLock { $0 = 250_000_000 }
            return makeStubTarget(mode: mode)
        }
        let coordinator2 = RecordingCoordinator(dependencies: deps)
        await coordinator2.start(.screen)

        check(coordinator2.state.isIdle, "#49 review: mid-selection disk drop (< 500 MB) returns to idle")
        check(sessionCreated == 0, "#49 review: mid-selection disk drop never starts session")
        check(notifications.contains { $0.0 == "Not enough disk space" && $0.1.contains("500 MB") }, "#49 review: mid-selection disk drop posts disk warning notification")
    }

    // 4. Hidden HUD re-shows when a NEW mic or disk warning appears (but not on repeat samples of an existing warning).
    do {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appending(path: "macsnap-issue49-hud-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        var showHUDCount = 0
        var hideHUDCount = 0
        let freeBytes = Mutex<Int64?>(10_000_000_000)

        var deps = RecordingCoordinator.Dependencies(
            hasScreenPermission: { true },
            requestScreenPermission: {},
            selectTarget: { mode in makeStubTarget(mode: mode) },
            recordSystemAudio: { false },
            recordMicrophone: { true },
            requestMicrophoneAccess: { true },
            countdownDuration: { .off },
            recordingFrameRate: { .fps30 },
            showCaptureNotification: { false },
            prepareSaveFolder: { tempDir },
            makeSession: { _, outputURL, _, _, _, _ in CleanRecordingsStubSession(outputURL: outputURL) },
            startEventMonitor: { _, _, _ in .init(stop: {}, isKeyTimingEnabled: { false }) },
            postNotification: { _, _ in }
        )
        deps.showsRecordingControls = { true }
        deps.showControls = { _ in showHUDCount += 1 }
        deps.hideControls = { hideHUDCount += 1 }
        deps.availableDiskSpaceBytes = { _ in freeBytes.withLock { $0 } }
        deps.diskSpacePollInterval = .milliseconds(30)
        deps.availableMicrophones = { [RecordingAudioInputDevice(id: "mic-1", name: "Studio Mic", isDefault: true)] }
        deps.selectedMicrophoneDeviceID = { "mic-1" }

        let coordinator = RecordingCoordinator(dependencies: deps)
        await coordinator.start(.screen)
        check(showHUDCount == 1 && !coordinator.areControlsHidden, "#49 review: HUD shown initially")

        // User hides HUD.
        coordinator.hideControls()
        check(coordinator.areControlsHidden && hideHUDCount == 1, "#49 review: HUD hidden by user")

        // New mic silence warning appears -> HUD must show again!
        coordinator.handleMicrophoneLevelSample(0.0, at: 10.0)
        coordinator.handleMicrophoneLevelSample(0.0, at: 15.0)
        check(coordinator.showsMicrophoneWarning, "#49 review: mic warning activated")
        check(!coordinator.areControlsHidden && showHUDCount == 2, "#49 review: hidden HUD re-shown on new mic warning")

        // User hides HUD again while mic warning is STILL active -> subsequent silent sample must NOT pop it back up.
        coordinator.hideControls()
        check(coordinator.areControlsHidden && hideHUDCount == 2, "#49 review: HUD hidden while mic warning active")
        coordinator.handleMicrophoneLevelSample(0.0, at: 15.5)
        check(coordinator.areControlsHidden && showHUDCount == 2, "#49 review: ongoing mic warning does not re-open hidden HUD")

        // Clear mic warning (1s sustained audio), keep HUD hidden.
        coordinator.handleMicrophoneLevelSample(0.4, at: 16.0)
        coordinator.handleMicrophoneLevelSample(0.4, at: 17.0)
        check(!coordinator.showsMicrophoneWarning, "#49 review: mic warning cleared after 1s audio")
        check(coordinator.areControlsHidden, "#49 review: clearing warning keeps HUD hidden")

        // Same silence warning coming back after speech MUST NOT undo the user's HUD hide!
        coordinator.handleMicrophoneLevelSample(0.0, at: 18.0)
        coordinator.handleMicrophoneLevelSample(0.0, at: 23.0)
        check(coordinator.showsMicrophoneWarning, "#49 review: silence warning returned after 5s quiet")
        check(coordinator.areControlsHidden && showHUDCount == 2, "#49 review: recurring silence warning does not re-show hidden HUD")

        // Pause & resume resets silence detector; going quiet again MUST STILL NOT undo the user's HUD hide!
        await coordinator.pause()
        await coordinator.resume()
        coordinator.handleMicrophoneLevelSample(0.0, at: 30.0)
        coordinator.handleMicrophoneLevelSample(0.0, at: 35.0)
        check(coordinator.showsMicrophoneWarning, "#49 review: silence warning returned after pause/resume")
        check(coordinator.areControlsHidden && showHUDCount == 2, "#49 review: silence warning after pause/resume does not re-show hidden HUD")

        // A genuinely NEW warning kind (disconnect) DOES re-show the hidden HUD even while silence was already dismissed!
        coordinator.handleMicrophoneDeviceListChanged(disconnectedDeviceID: "mic-1")
        check(!coordinator.areControlsHidden && showHUDCount == 3, "#49 review: new warning kind (disconnect) re-shows hidden HUD")

        // Hide again (dismissing disconnect too), then a NEW warning kind (low disk < 2 GB) re-shows the HUD!
        coordinator.hideControls()
        check(coordinator.areControlsHidden && hideHUDCount == 3, "#49 review: HUD hidden after disconnect warning")

        freeBytes.withLock { $0 = 1_200_000_000 } // < 2 GB low disk warning
        let deadline = ContinuousClock.now + .seconds(2)
        while coordinator.areControlsHidden && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        check(coordinator.diskSpaceStatus.showsWarning, "#49 review: low disk warning became active")
        check(!coordinator.areControlsHidden && showHUDCount == 4, "#49 review: hidden HUD re-shown on new disk warning")

        await coordinator.stop()

        // Next take resets dismissed warning kinds so silence can surface once on a fresh take.
        freeBytes.withLock { $0 = 10_000_000_000 }
        await coordinator.start(.screen)
        check(showHUDCount == 5, "#49 review: fresh take shows HUD")
        coordinator.hideControls()
        check(coordinator.areControlsHidden, "#49 review: fresh take HUD hidden")
        coordinator.handleMicrophoneLevelSample(0.0, at: 50.0)
        coordinator.handleMicrophoneLevelSample(0.0, at: 55.0)
        check(!coordinator.areControlsHidden && showHUDCount == 6, "#49 review: dismissed warning kinds reset between takes")
        await coordinator.stop()

        // Regression (a): silence warning surfaces while HUD is visible -> user speaks for 1 s (clears) ->
        // user hides HUD -> 5 s of silence returns -> HUD must STAY hidden, while an unseen kind still re-shows it.
        showHUDCount = 0
        hideHUDCount = 0
        await coordinator.start(.screen)
        check(showHUDCount == 1 && !coordinator.areControlsHidden, "#49 review (a): HUD starts visible")
        coordinator.handleMicrophoneLevelSample(0.0, at: 100.0)
        coordinator.handleMicrophoneLevelSample(0.0, at: 105.0)
        check(coordinator.showsMicrophoneWarning && !coordinator.areControlsHidden, "#49 review (a): silence warning shown while HUD visible")
        coordinator.handleMicrophoneLevelSample(0.4, at: 106.0)
        coordinator.handleMicrophoneLevelSample(0.4, at: 107.0)
        check(!coordinator.showsMicrophoneWarning, "#49 review (a): 1 s of speech clears silence warning")
        coordinator.hideControls()
        check(coordinator.areControlsHidden && hideHUDCount == 1, "#49 review (a): user hides HUD after warning cleared")
        coordinator.handleMicrophoneLevelSample(0.0, at: 108.0)
        coordinator.handleMicrophoneLevelSample(0.0, at: 113.0)
        check(coordinator.showsMicrophoneWarning, "#49 review (a): silence warning activates again after 5 s")
        check(coordinator.areControlsHidden && showHUDCount == 1, "#49 review (a): previously seen silence warning does not re-show hidden HUD")
        coordinator.handleMicrophoneDeviceListChanged(disconnectedDeviceID: "mic-1")
        check(!coordinator.areControlsHidden && showHUDCount == 2, "#49 review (a): unseen warning kind (disconnect) still re-shows hidden HUD")
        await coordinator.discard()

        // Regression (b): silence warning surfaces while HUD is visible -> pause resets detector ->
        // user hides HUD during pause -> resume -> 5 s of silence -> HUD must STAY hidden; restart resets seen kinds.
        showHUDCount = 0
        hideHUDCount = 0
        await coordinator.start(.screen)
        check(showHUDCount == 1 && !coordinator.areControlsHidden, "#49 review (b): HUD starts visible")
        coordinator.handleMicrophoneLevelSample(0.0, at: 200.0)
        coordinator.handleMicrophoneLevelSample(0.0, at: 205.0)
        check(coordinator.showsMicrophoneWarning, "#49 review (b): silence warning shown while HUD visible")
        await coordinator.pause()
        check(!coordinator.showsMicrophoneWarning, "#49 review (b): pause clears active silence detector")
        coordinator.hideControls()
        check(coordinator.areControlsHidden && hideHUDCount == 1, "#49 review (b): user hides HUD during pause")
        await coordinator.resume()
        coordinator.handleMicrophoneLevelSample(0.0, at: 210.0)
        coordinator.handleMicrophoneLevelSample(0.0, at: 215.0)
        check(coordinator.showsMicrophoneWarning, "#49 review (b): silence warning activates again 5 s after resume")
        check(coordinator.areControlsHidden && showHUDCount == 1, "#49 review (b): previously seen silence warning does not re-show HUD after pause/resume")

        // Restart resets seenWarningKindsForTake so silence can surface on the restarted take.
        await coordinator.restart()
        check(showHUDCount == 2 && !coordinator.areControlsHidden, "#49 review (b): restart shows HUD on new take")
        coordinator.hideControls()
        coordinator.handleMicrophoneLevelSample(0.0, at: 220.0)
        coordinator.handleMicrophoneLevelSample(0.0, at: 225.0)
        check(!coordinator.areControlsHidden && showHUDCount == 3, "#49 review (b): restart resets seen warning kinds")
        await coordinator.stop()
    }
}

private func testShortcutOverlayIssue51(screenshotDir: URL?) async throws {
    print("Running testShortcutOverlayIssue51...")

    // 1. Setting defaults to off.
    check(AppPreferences.defaultRecordingShowKeyboardShortcuts == false, "#51: shortcut overlay defaults to off")
    check(RecordingToolbarState().showKeyboardShortcuts == false, "#51: toolbar state defaults shortcut overlay to off")

    // 2. Privacy filter: plain typing, Option-only characters, and bare Delete are never stored;
    //    ⌘/⌃ combos, navigation/F-keys, and modified Delete are stored as display glyphs.
    do {
        let usMap: [UInt16: String] = [
            UInt16(kVK_ANSI_A): "a",
            UInt16(kVK_ANSI_C): "c",
            UInt16(kVK_ANSI_E): "e",
            UInt16(kVK_ANSI_G): "g",
            UInt16(kVK_ANSI_I): "i",
            UInt16(kVK_ANSI_K): "k",
            UInt16(kVK_ANSI_L): "l",
            UInt16(kVK_ANSI_S): "s",
            UInt16(kVK_ANSI_T): "t",
            UInt16(kVK_ANSI_V): "v",
            UInt16(kVK_ANSI_Z): "z",
            UInt16(kVK_ANSI_2): "2",
            UInt16(kVK_ANSI_4): "4",
            UInt16(kVK_ANSI_Slash): "/",
        ]
        let usResolver: (UInt16) -> String? = { usMap[$0] }

        // Plain typing (no modifiers or Shift only) MUST return nil.
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_A), modifiers: [], isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: plain letter 'a' is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_A), modifiers: .shift, isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: Shift + letter ('A') is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_4), modifiers: [], isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: plain digit '4' is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_4), modifiers: .shift, isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: Shift + digit ('$') is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_Slash), modifiers: [], isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: plain symbol '/' is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_Slash), modifiers: .shift, isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: Shift + symbol ('?') is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_Space), modifiers: [], isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: plain Space is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_Space), modifiers: .shift, isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: Shift + Space is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_Space), modifiers: .option, isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: Option + Space (NBSP) is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_Command), modifiers: .command, isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: bare Command key is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_CapsLock), modifiers: [], isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: Caps Lock is never stored")

        // Option-only character combos (with or without Shift) type characters on many layouts -> MUST return nil!
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_S), modifiers: .option, isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: Option+S (Polish ś) is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_L), modifiers: .option, isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: German Option+L (@) is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_A), modifiers: .option, isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: Polish Option+A (ą) is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_E), modifiers: .option, isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: US Option+E (accent dead key) is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_G), modifiers: .option, isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: US Option+G (©) is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_2), modifiers: .option, isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: US Option+2 (™) is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_A), modifiers: [.option, .shift], isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: Option+Shift+A is never stored")

        // Bare Delete / Forward Delete (and Shift-only Delete) are never recorded.
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_Delete), modifiers: [], isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: bare Backspace/Delete is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ForwardDelete), modifiers: [], isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: bare Forward Delete is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_Delete), modifiers: .shift, isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: Shift+Delete is never stored")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ForwardDelete), modifiers: .shift, isSecureInputEnabled: false, keyCapResolver: usResolver) == nil, "#51: Shift+Forward Delete is never stored")

        // Modifier combos with ⌘ or ⌃ (with or without ⌥/⇧) stored as display glyphs in Apple HIG order (⌃⌥⇧⌘).
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_C), modifiers: .command, isSecureInputEnabled: false, keyCapResolver: usResolver) == "⌘C", "#51: Command+C -> ⌘C")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_4), modifiers: [.shift, .command], isSecureInputEnabled: false, keyCapResolver: usResolver) == "⇧⌘4", "#51: Shift+Command+4 -> ⇧⌘4")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_C), modifiers: [.option, .command], isSecureInputEnabled: false, keyCapResolver: usResolver) == "⌥⌘C", "#51: Command+Option+C -> ⌥⌘C")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_K), modifiers: [.control, .option], isSecureInputEnabled: false, keyCapResolver: usResolver) == "⌃⌥K", "#51: Control+Option+K -> ⌃⌥K")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_I), modifiers: [.option, .command], isSecureInputEnabled: false, keyCapResolver: usResolver) == "⌥⌘I", "#51: Option+Command+I -> ⌥⌘I")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_T), modifiers: [.control, .option, .shift, .command], isSecureInputEnabled: false, keyCapResolver: usResolver) == "⌃⌥⇧⌘T", "#51: all modifiers follow ⌃⌥⇧⌘ order")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_Space), modifiers: .command, isSecureInputEnabled: false, keyCapResolver: usResolver) == "⌘Space", "#51: Command+Space -> ⌘Space")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_A), modifiers: .control, isSecureInputEnabled: false, keyCapResolver: usResolver) == "⌃A", "#51: Control+A -> ⌃A")

        // Special keys (bare Return/Esc/Tab/arrows/F-keys, Option+arrows, Option/Command+Delete).
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_Return), modifiers: [], isSecureInputEnabled: false, keyCapResolver: usResolver) == "↩", "#51: Return -> ↩")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_Escape), modifiers: [], isSecureInputEnabled: false, keyCapResolver: usResolver) == "⎋", "#51: Escape -> ⎋")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_Tab), modifiers: .shift, isSecureInputEnabled: false, keyCapResolver: usResolver) == "⇧⇥", "#51: Shift+Tab -> ⇧⇥")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_Delete), modifiers: .option, isSecureInputEnabled: false, keyCapResolver: usResolver) == "⌥⌫", "#51: Option+Delete -> ⌥⌫")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ForwardDelete), modifiers: .option, isSecureInputEnabled: false, keyCapResolver: usResolver) == "⌥⌦", "#51: Option+Forward Delete -> ⌥⌦")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_Delete), modifiers: .command, isSecureInputEnabled: false, keyCapResolver: usResolver) == "⌘⌫", "#51: Command+Delete -> ⌘⌫")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_LeftArrow), modifiers: .option, isSecureInputEnabled: false, keyCapResolver: usResolver) == "⌥←", "#51: Option+Left -> ⌥←")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_LeftArrow), modifiers: [.option, .shift], isSecureInputEnabled: false, keyCapResolver: usResolver) == "⌥⇧←", "#51: Option+Shift+Left -> ⌥⇧←")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_F5), modifiers: [], isSecureInputEnabled: false, keyCapResolver: usResolver) == "F5", "#51: F5 -> F5")

        // Auto-repeat suppressed.
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_Z), modifiers: .command, isSecureInputEnabled: false, isAutoRepeat: true, keyCapResolver: usResolver) == nil, "#51: auto-repeat keydown suppressed")

        // Secure Event Input respected for BOTH combos and special keys.
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_C), modifiers: .command, isSecureInputEnabled: true, keyCapResolver: usResolver) == nil, "#51: secure input blocks modifier combo")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_Return), modifiers: [], isSecureInputEnabled: true, keyCapResolver: usResolver) == nil, "#51: secure input blocks special keys")

        // Keyboard layout mapping (e.g. AZERTY where physical kVK_ANSI_A is 'q' and kVK_ANSI_W is 'z').
        let azertyResolver: (UInt16) -> String? = { code in
            switch code {
            case UInt16(kVK_ANSI_A): "q"
            case UInt16(kVK_ANSI_W): "z"
            default: nil
            }
        }
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_A), modifiers: .command, isSecureInputEnabled: false, keyCapResolver: azertyResolver) == "⌘Q", "#51: keyboard layout mapping maps physical ANSI A to ⌘Q on AZERTY")
        check(RecordingShortcutFormatter.format(keyCode: UInt16(kVK_ANSI_W), modifiers: .command, isSecureInputEnabled: false, keyCapResolver: azertyResolver) == "⌘Z", "#51: keyboard layout mapping maps physical ANSI W to ⌘Z on AZERTY")

        // Live macOS UCKeyTranslate / TISCopyCurrentKeyboardLayoutInputSource returns a printable keycap for ANSI C.
        let liveKeyCap = RecordingShortcutFormatter.currentLayoutKeyCap(for: UInt16(kVK_ANSI_C))
        check(liveKeyCap?.isEmpty == false, "#51: live UCKeyTranslate resolves a keycap glyph for current keyboard layout")
    }

    // 3. RecordingEventMonitor respects setting off, setting on, plain typing filter, and secure input;
    //    when setting is off, JSON sidecar writes nothing new.
    do {
        let mapper = RecordingCoordinateMapper(
            primaryDisplayHeight: 900,
            sourceFrameCG: CGRect(x: 0, y: 0, width: 1440, height: 900),
            videoWidth: 1440,
            videoHeight: 900
        )
        let source = RecordingEventLog.SourceMetadata(
            mode: .screen,
            displayID: 1,
            windowID: nil,
            windowTitle: nil,
            applicationName: nil,
            initialGeometry: .init(
                t: 0,
                sourceRect: .init(x: 0, y: 0, width: 1440, height: 900),
                displayBounds: .init(x: 0, y: 0, width: 1440, height: 900),
                scaleFactor: 1.0
            )
        )
        let audio = RecordingEventLog.AudioMetadata(systemAudioCaptured: false, microphoneRequested: false, microphoneCaptured: false)

        // Setting OFF: nothing new written even when shortcuts are pressed.
        let offWriter = RecordingEventLogWriter()
        offWriter.recordVideoFrame(ptsSeconds: 100.0)
        var resolverCalledWhenOff = false
        let offMonitor = RecordingEventMonitor(
            mapper: mapper,
            writer: offWriter,
            trackedWindowID: nil,
            displayBoundsCG: CGRect(x: 0, y: 0, width: 1440, height: 900),
            scaleFactor: 1.0,
            recordShortcuts: false,
            isSecureInputEnabled: { false },
            keyCapResolver: { _ in
                resolverCalledWhenOff = true
                return "C"
            }
        )
        offMonitor.handleKeyDownForTesting(keyCode: UInt16(kVK_ANSI_C), modifiers: .command, hostTime: 101.0)
        offMonitor.handleKeyDownForTesting(keyCode: UInt16(kVK_Return), modifiers: [], hostTime: 102.0)

        let offLog = offWriter.buildLog(
            videoFileName: "off.mp4",
            source: source,
            videoWidth: 1440,
            videoHeight: 900,
            targetFrameRate: 60,
            scaleFactor: 1.0,
            audio: audio,
            keyTimingEnabled: true,
            encodedDuration: 5.0,
            stopHostTime: 105.0
        )
        check(!resolverCalledWhenOff, "#51: keyCapResolver is never called when setting is off")
        check(offLog.shortcutEvents == nil, "#51: shortcutEvents is nil when setting is off")
        check(offLog.events.count == 2, "#51: keyDown timing still recorded identically when setting is off")
        let offJSONData = try offLog.encodeJSON()
        let offJSONObj = try JSONSerialization.jsonObject(with: offJSONData) as? [String: Any]
        check(offJSONObj?["shortcutEvents"] == nil, "#51: encoded JSON omits shortcutEvents key when setting is off")

        // Setting ON: records combos & special keys, drops plain typing & secure input.
        let onWriter = RecordingEventLogWriter()
        onWriter.recordVideoFrame(ptsSeconds: 200.0)
        var secureActive = false
        let onMonitor = RecordingEventMonitor(
            mapper: mapper,
            writer: onWriter,
            trackedWindowID: nil,
            displayBoundsCG: CGRect(x: 0, y: 0, width: 1440, height: 900),
            scaleFactor: 1.0,
            recordShortcuts: true,
            isSecureInputEnabled: { secureActive },
            keyCapResolver: { code in
                switch code {
                case UInt16(kVK_ANSI_P): "p"
                case UInt16(kVK_ANSI_C): "c"
                case UInt16(kVK_ANSI_4): "4"
                default: nil
                }
            }
        )
        // Plain typing + Shift+letter -> never stored.
        onMonitor.handleKeyDownForTesting(keyCode: UInt16(kVK_ANSI_P), modifiers: [], hostTime: 200.5)
        onMonitor.handleKeyDownForTesting(keyCode: UInt16(kVK_ANSI_P), modifiers: .shift, hostTime: 200.7)
        // Combos -> stored as display glyphs.
        onMonitor.handleKeyDownForTesting(keyCode: UInt16(kVK_ANSI_C), modifiers: .command, hostTime: 201.0)
        onMonitor.handleKeyDownForTesting(keyCode: UInt16(kVK_ANSI_4), modifiers: [.shift, .command], hostTime: 202.0)
        // Secure input active -> record nothing!
        secureActive = true
        onMonitor.handleKeyDownForTesting(keyCode: UInt16(kVK_ANSI_C), modifiers: .command, hostTime: 202.5)
        onMonitor.handleKeyDownForTesting(keyCode: UInt16(kVK_Return), modifiers: [], hostTime: 202.7)
        secureActive = false
        onMonitor.handleKeyDownForTesting(keyCode: UInt16(kVK_Return), modifiers: [], hostTime: 203.0)

        let onLog = onWriter.buildLog(
            createdAt: Date(timeIntervalSince1970: 1_796_500_000),
            videoFileName: "on.mp4",
            source: source,
            videoWidth: 1440,
            videoHeight: 900,
            targetFrameRate: 60,
            scaleFactor: 1.0,
            audio: audio,
            keyTimingEnabled: true,
            encodedDuration: 5.0,
            stopHostTime: 205.0
        )
        let expectedShortcuts = [
            RecordingEventLog.ShortcutEvent(t: 1.0, display: "⌘C"),
            RecordingEventLog.ShortcutEvent(t: 2.0, display: "⇧⌘4"),
            RecordingEventLog.ShortcutEvent(t: 3.0, display: "↩"),
        ]
        check(onLog.shortcutEvents == expectedShortcuts, "#51: monitor records only eligible non-secure shortcuts as display glyphs")

        // Round-trip JSON contains ONLY 't' and 'display' keys (never keyCode/rawKey).
        let encoded = try onLog.encodeJSON()
        let decoded = try RecordingEventLog.decodeJSON(encoded)
        check(decoded == onLog, "#51: RecordingEventLog with shortcutEvents round-trips cleanly")
        let onObj = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        let rawShortcuts = onObj?["shortcutEvents"] as? [[String: Any]] ?? []
        check(rawShortcuts.count == 3, "#51: JSON contains 3 shortcutEvents")
        for item in rawShortcuts {
            check(Set(item.keys) == ["t", "display"], "#51: each shortcutEvent JSON object only stores 't' and 'display'")
        }
    }

    // 4. All legacy sidecar fixtures in scripts/fixtures/recording/ decode unchanged.
    do {
        let fixturesDir = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .appending(path: "fixtures/recording", directoryHint: .isDirectory)
        let files = try FileManager.default.contentsOfDirectory(
            at: fixturesDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }

        let eventFixtures = files.filter { $0.lastPathComponent.hasSuffix(".events.json") }
        check(eventFixtures.count >= 7, "#51: found all recording fixture .events.json files (\(eventFixtures.count))")
        for url in eventFixtures {
            let data = try Data(contentsOf: url)
            let decoded = try RecordingEventLog.decodeJSON(data)
            check(decoded.shortcutEvents == nil, "#51: legacy fixture \(url.lastPathComponent) decodes with nil shortcutEvents")
        }

        let editFixture = fixturesDir.appending(path: "topbar-hover-nav-26s.macsnap-edit.json")
        let editProject = try RecordingEditProject.load(from: editFixture)
        check(editProject.showKeyboardShortcuts == true, "#51: legacy .macsnap-edit.json decodes with showKeyboardShortcuts defaulting to true")
    }

    // 5. Pause/resume mapping of shortcut events (both pause-span fallback and exact segment mapping).
    do {
        let source = RecordingEventLog.SourceMetadata(
            mode: .screen,
            displayID: 1,
            windowID: nil,
            windowTitle: nil,
            applicationName: nil,
            initialGeometry: .init(
                t: 0,
                sourceRect: .init(x: 0, y: 0, width: 1280, height: 720),
                displayBounds: .init(x: 0, y: 0, width: 1280, height: 720),
                scaleFactor: 1.0
            )
        )
        let audio = RecordingEventLog.AudioMetadata(systemAudioCaptured: false, microphoneRequested: false, microphoneCaptured: false)

        // (a) Pause-span fallback: anchor 100.0, paused 102.0...106.0 (4s pause), stop 110.0 (6s video).
        let pauseWriter = RecordingEventLogWriter()
        pauseWriter.recordVideoFrame(ptsSeconds: 100.0)
        pauseWriter.appendShortcut(hostTime: 99.5, display: "⌘A")  // pre-start -> dropped
        pauseWriter.appendShortcut(hostTime: 101.0, display: "⌘C") // t = 1.0
        pauseWriter.recordPause(fromHostTime: 102.0, toHostTime: 106.0)
        pauseWriter.appendShortcut(hostTime: 103.5, display: "⌘X") // inside pause -> dropped
        pauseWriter.appendShortcut(hostTime: 107.5, display: "⌘V") // shifted by -4.0 -> t = 3.5

        let pauseLog = pauseWriter.buildLog(
            videoFileName: "paused.mp4",
            source: source,
            videoWidth: 1280,
            videoHeight: 720,
            targetFrameRate: 60,
            scaleFactor: 1.0,
            audio: audio,
            keyTimingEnabled: true,
            encodedDuration: 6.0,
            stopHostTime: 110.0
        )
        check(pauseLog.shortcutEvents?.count == 2, "#51: pause fallback drops pre-start & paused shortcuts")
        if let list = pauseLog.shortcutEvents, list.count == 2 {
            check(list[0].display == "⌘C", "#51: first shortcut before pause kept")
            checkApprox(list[0].t, 1.0, tolerance: 1e-6, "#51: pre-pause timestamp preserved")
            check(list[1].display == "⌘V", "#51: post-pause shortcut kept")
            checkApprox(list[1].t, 3.5, tolerance: 1e-6, "#51: post-pause timestamp shifted by paused duration")
        }

        // (b) Exact joined-segment mapping: seg1 [100..103] @ fileOffset 0.0, seg2 [108..112] @ fileOffset 3.0.
        let segWriter = RecordingEventLogWriter()
        segWriter.setSegments([
            RecordingTimelineSegment(startHostTime: 100.0, fileOffset: 0.0, duration: 3.0),
            RecordingTimelineSegment(startHostTime: 108.0, fileOffset: 3.0, duration: 4.0),
        ])
        segWriter.appendShortcut(hostTime: 101.5, display: "⌘C") // seg1 -> 1.5
        segWriter.appendShortcut(hostTime: 105.0, display: "⌘X") // between segments -> dropped
        segWriter.appendShortcut(hostTime: 109.25, display: "⌘V") // seg2 -> 3.0 + 1.25 = 4.25
        segWriter.appendShortcut(hostTime: 113.0, display: "⌘Q") // after last segment -> dropped

        let segLog = segWriter.buildLog(
            videoFileName: "segmented.mp4",
            source: source,
            videoWidth: 1280,
            videoHeight: 720,
            targetFrameRate: 60,
            scaleFactor: 1.0,
            audio: audio,
            keyTimingEnabled: true,
            encodedDuration: 7.0,
            stopHostTime: 112.0
        )
        check(segLog.shortcutEvents?.count == 2, "#51: segment mapping drops between/after-segment shortcuts")
        if let list = segLog.shortcutEvents, list.count == 2 {
            check(list[0].display == "⌘C", "#51: segment 1 shortcut kept")
            checkApprox(list[0].t, 1.5, tolerance: 1e-6, "#51: segment 1 timestamp mapped")
            check(list[1].display == "⌘V", "#51: segment 2 shortcut kept")
            checkApprox(list[1].t, 4.25, tolerance: 1e-6, "#51: segment 2 timestamp mapped with fileOffset")
        }
    }

    // 6. Overlay timing (1.2s, fade in/out) and repeat stacking ("⌘Z ×3").
    do {
        let timeline = ShortcutOverlayTimeline(events: [
            .init(t: 1.0, display: "⌘Z"),
            .init(t: 1.3, display: "⌘Z"),
            .init(t: 1.6, display: "⌘Z"),
            .init(t: 4.0, display: "⌘C"),
            .init(t: 4.5, display: "⌘V"),
            .init(t: 8.0, display: "⌘Z"),
        ])

        // Before first shortcut: hidden.
        check(timeline.state(at: 0.99) == nil, "#51: hidden before first shortcut")

        // Fade-in at start of ⌘Z (1.0 .. 1.14).
        let fadeIn = timeline.state(at: 1.05)
        check(fadeIn?.formattedLabel == "⌘Z", "#51: first press shows ⌘Z without premature repeat count")
        check((fadeIn?.opacity ?? 0) > 0.1 && (fadeIn?.opacity ?? 1) < 0.95, "#51: fades in smoothly during fadeInDuration")

        // Stacked count increments live as each press arrives!
        let secondPress = timeline.state(at: 1.35)
        check(secondPress?.formattedLabel == "⌘Z ×2", "#51: second quick press stacks to ⌘Z ×2")
        checkApprox(secondPress?.opacity ?? 0, 1.0, tolerance: 1e-6, "#51: stacked press holds full opacity")

        let thirdPress = timeline.state(at: 1.70)
        check(thirdPress?.formattedLabel == "⌘Z ×3", "#51: third quick press stacks to ⌘Z ×3")
        checkApprox(thirdPress?.opacity ?? 0, 1.0, tolerance: 1e-6, "#51: holds full opacity through hold window")

        // Extends expiry to 1.6 + 1.2 = 2.8; fades out between 2.52 and 2.80.
        let fadingOut = timeline.state(at: 2.70)
        check(fadingOut?.formattedLabel == "⌘Z ×3", "#51: keeps ⌘Z ×3 during fade-out")
        check((fadingOut?.opacity ?? 0) > 0.05 && (fadingOut?.opacity ?? 1) < 0.9, "#51: fades out smoothly before 2.8s")
        check(timeline.state(at: 2.80) == nil, "#51: hidden at expiry 2.8s")

        // Different shortcut interrupts previous cue cleanly.
        check(timeline.state(at: 4.49)?.formattedLabel == "⌘C", "#51: ⌘C visible right before ⌘V")
        check(timeline.state(at: 4.55)?.formattedLabel == "⌘V", "#51: ⌘V replaces ⌘C cleanly")
        check(timeline.state(at: 5.70) == nil, "#51: ⌘V expires at 4.5 + 1.2 = 5.7s")

        // Repeat after expiry starts fresh count = 1.
        check(timeline.state(at: 8.2)?.formattedLabel == "⌘Z", "#51: later ⌘Z starts fresh without old stack count")
    }

    // 7. Output-space rendering (unaffected by auto-zoom) & Editor toggle + Undo/Redo + E2E export.
    do {
        let sourceSize = CGSize(width: 1280, height: 720)
        let shortcutEvent = RecordingEventLog.ShortcutEvent(t: 1.0, display: "⌘Z")
        let log = RecordingEventLog(
            createdAt: Date(timeIntervalSince1970: 1_796_600_000),
            videoFileName: "shortcuts.mp4",
            source: .init(
                mode: .screen,
                displayID: 1,
                windowID: nil,
                windowTitle: nil,
                applicationName: nil,
                initialGeometry: .init(
                    t: 0,
                    sourceRect: .init(x: 0, y: 0, width: 1280, height: 720),
                    displayBounds: .init(x: 0, y: 0, width: 1280, height: 720),
                    scaleFactor: 1.0
                )
            ),
            video: .init(width: 1280, height: 720, targetFrameRate: 30, duration: 3.0, scaleFactor: 1.0, showsSystemCursor: false),
            audio: .init(systemAudioCaptured: false, microphoneRequested: false, microphoneCaptured: false),
            keyTimingEnabled: true,
            cursorSamples: [.init(t: 0, x: 100, y: 100, inside: true)],
            events: [],
            geometryUpdates: [],
            shortcutEvents: [shortcutEvent, .init(t: 1.2, display: "⌘Z"), .init(t: 1.4, display: "⌘Z")]
        )

        let zoomSegment = ZoomSegment(startTime: 0.0, endTime: 3.0, zoomLevel: 2.2, focus: ZoomFocusPoint(x: 0.25, y: 0.25))
        let unzoomedPlan = RecordingRenderPlan.make(
            eventLog: log,
            overrideSegments: [],
            sourceSize: sourceSize,
            duration: 3.0,
            frameRate: 30,
            config: RecordingExportConfig(
                codec: .h264,
                resolution: .source,
                autoZoomEnabled: false,
                plannerConfig: .default,
                cursorStyle: RecordingCursorStyle(size: .normal, showClickHighlight: false, hideWhenIdle: true, idleHideDelaySeconds: 0.1, smoothingEnabled: true),
                frameStyle: .none,
                showKeyboardShortcuts: true
            )
        )
        let zoomedPlan = RecordingRenderPlan.make(
            eventLog: log,
            overrideSegments: [zoomSegment],
            sourceSize: sourceSize,
            duration: 3.0,
            frameRate: 30,
            config: RecordingExportConfig(
                codec: .h264,
                resolution: .source,
                autoZoomEnabled: true,
                plannerConfig: .default,
                cursorStyle: RecordingCursorStyle(size: .normal, showClickHighlight: false, hideWhenIdle: true, idleHideDelaySeconds: 0.1, smoothingEnabled: true),
                frameStyle: .none,
                showKeyboardShortcuts: true
            )
        )
        let hiddenPlan = RecordingRenderPlan.make(
            eventLog: log,
            overrideSegments: [],
            sourceSize: sourceSize,
            duration: 3.0,
            frameRate: 30,
            config: RecordingExportConfig(
                codec: .h264,
                resolution: .source,
                autoZoomEnabled: false,
                plannerConfig: .default,
                cursorStyle: RecordingCursorStyle(size: .normal, showClickHighlight: false, hideWhenIdle: true, idleHideDelaySeconds: 0.1, smoothingEnabled: true),
                frameStyle: .none,
                showKeyboardShortcuts: false
            )
        )

        let renderer = RecordingFrameRenderer()
        let uniformSource = CIImage(color: CIColor(red: 0.92, green: 0.93, blue: 0.95, alpha: 1.0))
            .cropped(to: CGRect(origin: .zero, size: sourceSize))
        let ciContext = CIContext(options: [.cacheIntermediates: false])
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        let unzoomedImg = renderer.renderFrame(sourceImage: uniformSource, at: 1.6, plan: unzoomedPlan)
        let zoomedImg = renderer.renderFrame(sourceImage: uniformSource, at: 1.6, plan: zoomedPlan)
        let hiddenImg = renderer.renderFrame(sourceImage: uniformSource, at: 1.6, plan: hiddenPlan)

        // Sample bottom-center region (where pill sits) to verify pill is rendered & unaffected by 2.2x auto-zoom.
        let sampleRect = CGRect(x: 540, y: 24, width: 200, height: 80)
        func renderBytes(_ image: CIImage) -> [UInt8] {
            var buf = [UInt8](repeating: 0, count: Int(sampleRect.width) * Int(sampleRect.height) * 4)
            ciContext.render(image, toBitmap: &buf, rowBytes: Int(sampleRect.width) * 4, bounds: sampleRect, format: .RGBA8, colorSpace: sRGB)
            return buf
        }
        let unzoomedBytes = renderBytes(unzoomedImg)
        let zoomedBytes = renderBytes(zoomedImg)
        let hiddenBytes = renderBytes(hiddenImg)

        let pillPixelsUnzoomed = stride(from: 0, to: unzoomedBytes.count, by: 4).count(where: { unzoomedBytes[$0] < 160 })
        let pillPixelsHidden = stride(from: 0, to: hiddenBytes.count, by: 4).count(where: { hiddenBytes[$0] < 160 })
        var maxChannelDiff = 0
        for idx in 0..<unzoomedBytes.count {
            maxChannelDiff = max(maxChannelDiff, abs(Int(unzoomedBytes[idx]) - Int(zoomedBytes[idx])))
        }
        check(pillPixelsUnzoomed > 1500, "#51: shortcut pill renders visibly at bottom center (pillPixels=\(pillPixelsUnzoomed))")
        check(pillPixelsHidden == 0, "#51: showKeyboardShortcuts == false hides pill completely")
        check(maxChannelDiff == 0, "#51: shortcut pill in output space is byte-identical at 1.0x and 2.2x auto-zoom (maxDiff=\(maxChannelDiff))")

        // Verify WCAG AAA (>= 7:1) contrast of rendered white glyphs over the frosted pill composited onto pure white.
        let pureWhiteSource = CIImage(color: CIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
            .cropped(to: CGRect(origin: .zero, size: sourceSize))
        let pillOverWhite = renderer.renderFrame(sourceImage: pureWhiteSource, at: 1.6, plan: unzoomedPlan)
        let whiteBytes = renderBytes(pillOverWhite)
        func sRGBToLinear(_ byte: UInt8) -> Double {
            let v = Double(byte) / 255.0
            return v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
        }
        func relativeLuminance(at byteOffset: Int) -> Double {
            0.2126 * sRGBToLinear(whiteBytes[byteOffset])
                + 0.7152 * sRGBToLinear(whiteBytes[byteOffset + 1])
                + 0.0722 * sRGBToLinear(whiteBytes[byteOffset + 2])
        }
        let sampleW = Int(sampleRect.width)
        let sampleH = Int(sampleRect.height)
        var minPillX = sampleW
        var maxPillX = -1
        var minPillY = sampleH
        var maxPillY = -1
        for y in 0..<sampleH {
            for x in 0..<sampleW {
                let off = (y * sampleW + x) * 4
                if whiteBytes[off] < 120 {
                    minPillX = min(minPillX, x)
                    maxPillX = max(maxPillX, x)
                    minPillY = min(minPillY, y)
                    maxPillY = max(maxPillY, y)
                }
            }
        }
        var pillFillLuminances: [Double] = []
        var glyphLuminances: [Double] = []
        let inset = 6
        if maxPillX - minPillX > inset * 2, maxPillY - minPillY > inset * 2 {
            for y in (minPillY + inset)...(maxPillY - inset) {
                for x in (minPillX + inset)...(maxPillX - inset) {
                    let off = (y * sampleW + x) * 4
                    let lum = relativeLuminance(at: off)
                    if whiteBytes[off] < 120 {
                        pillFillLuminances.append(lum)
                    } else if whiteBytes[off] > 180 {
                        glyphLuminances.append(lum)
                    }
                }
            }
        }
        pillFillLuminances.sort()
        glyphLuminances.sort()
        let medianFillL = pillFillLuminances.isEmpty ? 1.0 : pillFillLuminances[pillFillLuminances.count / 2]
        let measuredTextL = glyphLuminances.isEmpty ? 0.0 : glyphLuminances[(glyphLuminances.count * 95) / 100]
        let contrastRatio = (measuredTextL + 0.05) / (medianFillL + 0.05)
        check(
            pillFillLuminances.count > 500 && glyphLuminances.count > 20 && measuredTextL > 0.85 && contrastRatio >= 7.0,
            "#51: frosted pill achieves >= 7:1 contrast over pure white using measured glyph luminance (ratio=\(contrastRatio), textL=\(measuredTextL), fillL=\(medianFillL), fillSamples=\(pillFillLuminances.count), glyphSamples=\(glyphLuminances.count))"
        )

        // Editor model toggle + Undo/Redo + persistence.
        let tempURL = FileManager.default.temporaryDirectory.appending(path: "macsnap-issue51-editor-\(UUID().uuidString).mp4")
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let editorModel = RecordingEditorModel(masterVideoURL: tempURL, persistsToDisk: false)
        editorModel.configureForTesting(duration: 3.0, sourceSize: sourceSize, eventLog: log)

        check(editorModel.hasRecordedShortcuts, "#51: editor detects recorded shortcuts")
        check(editorModel.recordedShortcutCount == 3, "#51: editor counts recorded shortcuts")
        check(editorModel.project.showKeyboardShortcuts == true, "#51: editor enables shortcut overlay by default when recorded")
        check(editorModel.renderPlan?.showKeyboardShortcuts == true, "#51: live preview render plan enables shortcut overlay")

        editorModel.setShowKeyboardShortcuts(false, undoManager: undoManager)
        check(editorModel.project.showKeyboardShortcuts == false, "#51: editor toggle disables shortcut overlay")
        check(editorModel.renderPlan?.showKeyboardShortcuts == false, "#51: live preview render plan updates immediately when toggled off")

        editorModel.performUndo(using: undoManager)
        check(editorModel.project.showKeyboardShortcuts == true, "#51: undo restores shortcut overlay toggle")
        check(editorModel.renderPlan?.showKeyboardShortcuts == true, "#51: undo restores live preview shortcut overlay")

        editorModel.performRedo(using: undoManager)
        check(editorModel.project.showKeyboardShortcuts == false, "#51: redo re-applies shortcut overlay toggle")

        let projectData = try editorModel.project.encodeJSON()
        let decodedProject = try RecordingEditProject.decodeJSON(projectData)
        check(decodedProject.showKeyboardShortcuts == false, "#51: RecordingEditProject persists showKeyboardShortcuts")
        editorModel.tearDown(undoManager: undoManager)

        // End-to-end MP4 export with shortcuts renders the overlay into the exported video.
        let e2eDir = FileManager.default.temporaryDirectory.appending(path: "macsnap-issue51-e2e-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: e2eDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: e2eDir) }

        let masterURL = e2eDir.appending(path: "take.mp4")
        let sidecarURL = RecordingFileNaming.eventsSidecarURL(for: masterURL)
        try await generateSyntheticMP4(at: masterURL, width: 640, height: 360, fps: 30, frameCount: 60, renderWorkspacePattern: true)
        let e2eLog = RecordingEventLog(
            createdAt: .now,
            videoFileName: masterURL.lastPathComponent,
            source: log.source,
            video: .init(width: 640, height: 360, targetFrameRate: 30, duration: 2.0, scaleFactor: 1.0, showsSystemCursor: false),
            audio: log.audio,
            keyTimingEnabled: true,
            cursorSamples: [.init(t: 0, x: 320, y: 180, inside: true)],
            events: [],
            geometryUpdates: [],
            shortcutEvents: [.init(t: 0.4, display: "⌘C")]
        )
        try RecordingEventLogWriter.write(e2eLog, to: sidecarURL)
        let exportResult = try await RecordingExporter.export(
            masterVideoURL: masterURL,
            eventLogURL: sidecarURL,
            config: RecordingExportConfig(
                codec: .h264,
                resolution: .source,
                autoZoomEnabled: false,
                plannerConfig: .default,
                cursorStyle: .default,
                frameStyle: .none,
                showKeyboardShortcuts: true
            )
        )
        check(FileManager.default.fileExists(atPath: exportResult.outputURL.path(percentEncoded: false)), "#51: E2E export with shortcuts succeeds")
        check(exportResult.outputSize == CGSize(width: 640, height: 360), "#51: E2E export preserves output size")
    }

    // 8. Offscreen screenshots for PR #51 (exported frames on light & dark content, Settings, and Editor Inspector).
    if let dir = screenshotDir {
        try saveShortcutOverlayScreenshots(to: dir)
    }
}

private func saveShortcutOverlayScreenshots(to dir: URL) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let ciContext = CIContext(options: [.cacheIntermediates: false])
    let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    func writeCIImage(_ image: CIImage, size: CGSize, to url: URL) throws {
        guard let cgImage = ciContext.createCGImage(image, from: CGRect(origin: .zero, size: size), format: .RGBA8, colorSpace: sRGB) else {
            throw NSError(domain: "ShortcutScreenshot", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to rasterize CIImage"])
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "ShortcutScreenshot", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
        }
        try png.write(to: url, options: .atomic)
    }

    func makeMockFrameImage(isDark: Bool, size: CGSize) throws -> CIImage {
        let view = ZStack {
            LinearGradient(
                colors: isDark
                    ? [Color(red: 0.10, green: 0.11, blue: 0.14), Color(red: 0.14, green: 0.16, blue: 0.21)]
                    : [Color(red: 0.90, green: 0.92, blue: 0.96), Color(red: 0.95, green: 0.96, blue: 0.98)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RoundedRectangle(cornerRadius: 16)
                .fill(isDark ? Color(red: 0.13, green: 0.14, blue: 0.17) : Color.white)
                .overlay {
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.10), lineWidth: 1)
                }
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(spacing: 8) {
                            Circle().fill(.red.opacity(0.85)).frame(width: 12, height: 12)
                            Circle().fill(.yellow.opacity(0.85)).frame(width: 12, height: 12)
                            Circle().fill(.green.opacity(0.85)).frame(width: 12, height: 12)
                            Spacer()
                            Text(isDark ? "RecordingFrameRenderer.swift — MacSnap" : "Product Launch Notes — Notes")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        Divider()
                        HStack(alignment: .top, spacing: 24) {
                            VStack(alignment: .leading, spacing: 12) {
                                ForEach(0..<6, id: \.self) { row in
                                    RoundedRectangle(cornerRadius: 5)
                                        .fill(row == 1 ? Color.accentColor.opacity(0.24) : Color.primary.opacity(0.08))
                                        .frame(width: 180, height: 22)
                                }
                            }
                            VStack(alignment: .leading, spacing: 14) {
                                Text(isDark ? "func renderFrame(sourceImage:at:plan:)" : "Keyboard Shortcut Overlay")
                                    .font(.system(size: 24, weight: .semibold, design: isDark ? .monospaced : .default))
                                    .foregroundStyle(.primary)
                                Text(isDark
                                     ? "Composes output-space keycap pills after auto-zoom and frame styling."
                                     : "Shows ⌘/⌃ shortcuts and navigation keys — plain typing, Option characters, and bare Delete are never recorded.")
                                    .font(.system(size: 16))
                                    .foregroundStyle(.secondary)
                                ForEach(0..<5, id: \.self) { idx in
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(Color.primary.opacity(idx == 2 ? 0.14 : 0.07))
                                        .frame(width: CGFloat(640 - idx * 45), height: 18)
                                }
                                Spacer()
                            }
                        }
                    }
                    .padding(24)
                }
                .padding(44)
                .shadow(color: .black.opacity(isDark ? 0.45 : 0.14), radius: 22, y: 10)
        }
        .frame(width: size.width, height: size.height)
        .environment(\.colorScheme, isDark ? .dark : .light)

        let appearance: NSAppearance.Name = isDark ? .darkAqua : .aqua
        let nsAppearance = NSAppearance(named: appearance)
        let hostingView = NSHostingView(rootView: view)
        hostingView.frame = CGRect(origin: .zero, size: size)
        hostingView.appearance = nsAppearance
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date.now.addingTimeInterval(0.05))
        hostingView.layoutSubtreeIfNeeded()
        guard let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) else {
            throw NSError(domain: "ShortcutScreenshot", code: 3, userInfo: [NSLocalizedDescriptionKey: "No bitmap rep"])
        }
        nsAppearance?.performAsCurrentDrawingAppearance {
            hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
        }
        guard let cg = rep.cgImage else {
            throw NSError(domain: "ShortcutScreenshot", code: 4, userInfo: [NSLocalizedDescriptionKey: "No CGImage"])
        }
        return CIImage(cgImage: cg)
    }

    let frameSize = CGSize(width: 1280, height: 720)
    let renderer = RecordingFrameRenderer()
    let baseSource = RecordingEventLog.SourceMetadata(
        mode: .screen,
        displayID: 1,
        windowID: nil,
        windowTitle: nil,
        applicationName: nil,
        initialGeometry: .init(
            t: 0,
            sourceRect: .init(x: 0, y: 0, width: 1280, height: 720),
            displayBounds: .init(x: 0, y: 0, width: 1280, height: 720),
            scaleFactor: 1.0
        )
    )
    let baseVideo = RecordingEventLog.VideoMetadata(width: 1280, height: 720, targetFrameRate: 60, duration: 5.0, scaleFactor: 1.0, showsSystemCursor: false)
    let baseAudio = RecordingEventLog.AudioMetadata(systemAudioCaptured: false, microphoneRequested: false, microphoneCaptured: false)

    // 1. Exported frame over LIGHT content showing "⇧⌘4"
    do {
        let lightSource = try makeMockFrameImage(isDark: false, size: frameSize)
        let lightLog = RecordingEventLog(
            createdAt: .now,
            videoFileName: "light.mp4",
            source: baseSource,
            video: baseVideo,
            audio: baseAudio,
            keyTimingEnabled: true,
            cursorSamples: [.init(t: 0.0, x: 760, y: 310, inside: true)],
            events: [],
            geometryUpdates: [],
            shortcutEvents: [.init(t: 1.0, display: "⇧⌘4")]
        )
        let plan = RecordingRenderPlan.make(
            eventLog: lightLog,
            overrideSegments: [],
            sourceSize: frameSize,
            duration: 5.0,
            frameRate: 60,
            config: RecordingExportConfig(
                codec: .h264,
                resolution: .source,
                autoZoomEnabled: false,
                plannerConfig: .default,
                cursorStyle: .default,
                frameStyle: .none,
                showKeyboardShortcuts: true
            )
        )
        let rendered = renderer.renderFrame(sourceImage: lightSource, at: 1.35, plan: plan)
        try writeCIImage(rendered, size: frameSize, to: dir.appending(path: "exported-frame-light.png"))
    }

    // 2. Exported frame over DARK content (with auto-zoom active!) showing stacked "⌘Z ×3"
    do {
        let darkSource = try makeMockFrameImage(isDark: true, size: frameSize)
        let darkLog = RecordingEventLog(
            createdAt: .now,
            videoFileName: "dark.mp4",
            source: baseSource,
            video: baseVideo,
            audio: baseAudio,
            keyTimingEnabled: true,
            cursorSamples: [.init(t: 0.0, x: 540, y: 260, inside: true)],
            events: [],
            geometryUpdates: [],
            shortcutEvents: [
                .init(t: 1.0, display: "⌘Z"),
                .init(t: 1.25, display: "⌘Z"),
                .init(t: 1.50, display: "⌘Z"),
            ]
        )
        let zoomSeg = ZoomSegment(startTime: 0.5, endTime: 4.0, zoomLevel: 1.5, focus: ZoomFocusPoint(x: 0.42, y: 0.36))
        let plan = RecordingRenderPlan.make(
            eventLog: darkLog,
            overrideSegments: [zoomSeg],
            sourceSize: frameSize,
            duration: 5.0,
            frameRate: 60,
            config: RecordingExportConfig(
                codec: .h264,
                resolution: .source,
                autoZoomEnabled: true,
                plannerConfig: .default,
                cursorStyle: .default,
                frameStyle: .framedDefault,
                showKeyboardShortcuts: true
            )
        )
        let rendered = renderer.renderFrame(sourceImage: darkSource, at: 1.75, plan: plan)
        try writeCIImage(rendered, size: frameSize, to: dir.appending(path: "exported-frame-dark-stacked.png"))
    }

    // 3. Settings → Recording → Cursor & Events section (Light & Dark) using ephemeral UserDefaults.
    let suiteName = "com.choiruladamm.macsnap.screenshot.\(UUID().uuidString)"
    let ephemeralDefaults = UserDefaults(suiteName: suiteName) ?? .standard
    defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
    ephemeralDefaults.set(true, forKey: AppPreferences.recordingShowKeyboardShortcutsKey)

    let appearances: [(suffix: String, appearance: NSAppearance.Name)] = [
        ("light", .aqua),
        ("dark", .darkAqua),
    ]
    for entry in appearances {
        let settingsSection = Form {
            RecordingCursorAndEventsSettingsSection(
                hasInputMonitoring: true,
                requestedInputMonitoring: false,
                onRequestInputMonitoring: {},
                onOpenInputMonitoringSettings: {}
            )
        }
        .formStyle(.grouped)
        .defaultAppStorage(ephemeralDefaults)

        try renderOffscreenView(
            settingsSection,
            size: CGSize(width: SettingsLayout.windowWidth, height: 390),
            appearance: entry.appearance,
            to: dir.appending(path: "settings-shortcuts-\(entry.suffix).png")
        )

        // 4. Editor Inspector showing the recording-level Keyboard Shortcuts section (Light & Dark).
        let inspectorLog = RecordingEventLog(
            createdAt: .now,
            videoFileName: "tutorial.mp4",
            source: baseSource,
            video: baseVideo,
            audio: baseAudio,
            keyTimingEnabled: true,
            cursorSamples: [.init(t: 0, x: 400, y: 300, inside: true)],
            events: [],
            geometryUpdates: [],
            shortcutEvents: [
                .init(t: 1.0, display: "⌘C"),
                .init(t: 2.2, display: "⇧⌘4"),
                .init(t: 3.0, display: "⌘Z"),
            ]
        )
        let inspectorProject = RecordingEditProject(
            segments: [
                ZoomSegment(startTime: 1.0, endTime: 4.5, zoomLevel: 1.8, focus: .center),
                ZoomSegment(startTime: 6.5, endTime: 10.0, zoomLevel: 1.8, focus: .center),
            ],
            trimRange: .full(duration: 12.0),
            showKeyboardShortcuts: true
        )
        let editorModel = RecordingEditorModel(
            masterVideoURL: URL(filePath: "/tmp/macsnap-preview.mp4"),
            persistsToDisk: false
        )
        editorModel.configureForTesting(
            duration: 12.0,
            sourceSize: frameSize,
            eventLog: inspectorLog,
            project: inspectorProject
        )
        try renderOffscreenView(
            RecordingEditorInspectorView(model: editorModel),
            size: CGSize(width: RecordingEditorInspectorView.width, height: 680),
            appearance: entry.appearance,
            to: dir.appending(path: "inspector-shortcuts-\(entry.suffix).png")
        )
        editorModel.tearDown()
    }
}

// MARK: - Issue #80: Recording toolbar menu state, readable footers, and fixed audio icon width

private struct ToolbarMenuSnapshotEntry: Identifiable {
    enum Kind {
        case separator
        case sectionHeader(String)
        case item(title: String, subtitle: String?, isChecked: Bool, isEnabled: Bool)
    }

    let id: Int
    let kind: Kind

    static func capture(from menu: NSMenu) -> [ToolbarMenuSnapshotEntry] {
        menu.update()
        var entries: [ToolbarMenuSnapshotEntry] = []
        for item in menu.items {
            if item.isSeparatorItem {
                if entries.isEmpty { continue }
                if case .separator = entries.last?.kind { continue }
                entries.append(ToolbarMenuSnapshotEntry(id: entries.count, kind: .separator))
            } else if item.isSectionHeader {
                entries.append(ToolbarMenuSnapshotEntry(id: entries.count, kind: .sectionHeader(item.title)))
            } else {
                entries.append(ToolbarMenuSnapshotEntry(
                    id: entries.count,
                    kind: .item(
                        title: item.title,
                        subtitle: item.subtitle,
                        isChecked: item.state == .on,
                        isEnabled: item.isEnabled
                    )
                ))
            }
        }
        while case .separator = entries.last?.kind {
            entries.removeLast()
        }
        return entries
    }
}

private struct ToolbarMenuSnapshotCardView: View {
    let title: String
    let entries: [ToolbarMenuSnapshotEntry]
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)

            VStack(alignment: .leading, spacing: 2) {
                ForEach(entries) { entry in
                    switch entry.kind {
                    case .separator:
                        Divider()
                            .padding(.vertical, 3)
                    case .sectionHeader(let text):
                        Text(text)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 2)
                    case .item(let itemTitle, let subtitle, let isChecked, let isEnabled):
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .frame(width: 12, height: 15)
                                .opacity(isChecked ? 1 : 0)

                            VStack(alignment: .leading, spacing: 1) {
                                Text(itemTitle)
                                    .font(.system(size: 13))
                                    .foregroundStyle(isEnabled ? .primary : .tertiary)
                                if let subtitle, !subtitle.isEmpty {
                                    Text(subtitle)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                    }
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 4)
            .frame(minWidth: 160, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(colorScheme == .dark ? Color(white: 0.16, opacity: 0.94) : Color(white: 0.98, opacity: 0.95))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.primary.opacity(colorScheme == .dark ? 0.16 : 0.1), lineWidth: 0.75)
                    }
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.16), radius: 14, y: 6)
            }
        }
    }
}

private func triggerMenuItem(_ item: NSMenuItem) {
    guard let action = item.action, let target = item.target else { return }
    _ = target.perform(action, with: item)
}

private func testToolbarMenuStateIssue80(screenshotDir: URL?) throws {
    print("Running testToolbarMenuStateIssue80...")
    _ = NSApplication.shared

    // 1. Countdown menu: native inline Picker sets NSMenuItem.state == .on on active choice and dispatches selection.
    do {
        var selected: RecordingCountdownDuration?
        let menu = NSHostingMenu(rootView: RecordingToolbarCountdownMenuContent(
            selection: .three,
            onSelect: { selected = $0 }
        ))
        menu.update()

        let activeItems = menu.items.filter { !$0.isSeparatorItem }
        check(activeItems.count == 4, "#80: countdown menu has 4 duration items")
        check(activeItems.allSatisfy(\.isEnabled), "#80: all countdown menu items are enabled")
        check(activeItems.first(where: { $0.title == "3 seconds" })?.state == .on, "#80: active countdown (3 seconds) has native checkmark")
        check(activeItems.filter { $0.state == .on }.map(\.title) == ["3 seconds"], "#80: exactly one countdown item is checked")

        if let tenItem = activeItems.first(where: { $0.title == "10 seconds" }) {
            triggerMenuItem(tenItem)
        }
        check(selected == .ten, "#80: triggering countdown menu item updates selection")

        let offMenu = NSHostingMenu(rootView: RecordingToolbarCountdownMenuContent(
            selection: .off,
            onSelect: { _ in }
        ))
        offMenu.update()
        check(offMenu.items.filter { !$0.isSeparatorItem && $0.state == .on }.map(\.title) == ["Off"], "#80: Off countdown shows checkmark when selected")
    }

    // 2. Options menu: native checkmarks for zoom style + toggles, renamed HUD item, readable subtitle, zero disabled text.
    do {
        var pickedZoom: ZoomStyle?
        var toggledHUD = false
        var toggledNotifications = false
        var toggledDesktopIcons = false
        var toggledShortcuts = false

        let menu = NSHostingMenu(rootView: RecordingToolbarOptionsMenuContent(
            zoomStyle: .follow,
            showRecordingHUD: true,
            hideNotifications: true,
            hideDesktopIcons: false,
            showKeyboardShortcuts: false,
            onSelectZoomStyle: { pickedZoom = $0 },
            onToggleShowRecordingHUD: { toggledHUD = true },
            onToggleHideNotifications: { toggledNotifications = true },
            onToggleHideDesktopIcons: { toggledDesktopIcons = true },
            onToggleShowKeyboardShortcuts: { toggledShortcuts = true }
        ))
        menu.update()

        let nonSeparators = menu.items.filter { !$0.isSeparatorItem }
        check(nonSeparators.allSatisfy(\.isEnabled), "#80: options menu has no washed-out disabled text items")

        let zoomHeader = nonSeparators.first(where: { $0.title == "Auto-Zoom Style" })
        check(zoomHeader?.isSectionHeader == true, "#80: Auto-Zoom Style is a native section header")
        check(nonSeparators.first(where: { $0.title == "Follow cursor" })?.state == .on, "#80: Follow cursor checked when active")
        check(nonSeparators.first(where: { $0.title == "Clicks only" })?.state == .off, "#80: Clicks only unchecked when Follow cursor is active")

        check(nonSeparators.first(where: { $0.title == "Show Recording Controls" }) == nil, "#80: Show Recording Controls renamed out of toolbar options menu")
        check(nonSeparators.first(where: { $0.title == RecordingToolbarOptionsMenuContent.showHUDTitle })?.state == .on, "#80: Show Recording HUD checked when enabled")
        check(nonSeparators.first(where: { $0.title == "Hide Notifications" })?.state == .on, "#80: Hide Notifications checked when enabled")
        check(nonSeparators.first(where: { $0.title == "Hide Desktop Icons" })?.state == .off, "#80: Hide Desktop Icons unchecked when disabled")

        let shortcutsHeader = nonSeparators.first(where: { $0.title == "Keyboard Shortcuts" })
        check(shortcutsHeader?.isSectionHeader == true, "#80: Keyboard Shortcuts is a native section header")
        let shortcutsItem = nonSeparators.first(where: { $0.title == "Show Keyboard Shortcuts in Recordings" })
        check(shortcutsItem?.state == .off, "#80: Show Keyboard Shortcuts unchecked when disabled")
        check(shortcutsItem?.subtitle == RecordingToolbarOptionsMenuContent.keyboardShortcutsSubtitle, "#80: shortcuts privacy note uses readable native menu item subtitle")

        if let clicksItem = nonSeparators.first(where: { $0.title == "Clicks only" }) { triggerMenuItem(clicksItem) }
        if let hudItem = nonSeparators.first(where: { $0.title == RecordingToolbarOptionsMenuContent.showHUDTitle }) { triggerMenuItem(hudItem) }
        if let notifItem = nonSeparators.first(where: { $0.title == "Hide Notifications" }) { triggerMenuItem(notifItem) }
        if let iconsItem = nonSeparators.first(where: { $0.title == "Hide Desktop Icons" }) { triggerMenuItem(iconsItem) }
        if let shortcutsItem { triggerMenuItem(shortcutsItem) }

        check(pickedZoom == .clicks, "#80: clicking Clicks only updates zoom style")
        check(toggledHUD, "#80: clicking Show Recording HUD fires toggle action")
        check(toggledNotifications, "#80: clicking Hide Notifications fires toggle action")
        check(toggledDesktopIcons, "#80: clicking Hide Desktop Icons fires toggle action")
        check(toggledShortcuts, "#80: clicking Show Keyboard Shortcuts fires toggle action")

        let flippedMenu = NSHostingMenu(rootView: RecordingToolbarOptionsMenuContent(
            zoomStyle: .clicks,
            showRecordingHUD: false,
            hideNotifications: false,
            hideDesktopIcons: true,
            showKeyboardShortcuts: true,
            onSelectZoomStyle: { _ in },
            onToggleShowRecordingHUD: {},
            onToggleHideNotifications: {},
            onToggleHideDesktopIcons: {},
            onToggleShowKeyboardShortcuts: {}
        ))
        flippedMenu.update()
        let flippedChecked = flippedMenu.items.filter { !$0.isSeparatorItem && $0.state == .on }.map(\.title)
        check(
            flippedChecked == ["Clicks only", "Hide Desktop Icons", "Show Keyboard Shortcuts in Recordings"],
            "#80: flipped options menu checkmarks reflect every updated toggle and picker state"
        )
    }

    // 3. Microphone menu: no duplicate System Default + (Default), native checkmarks, readable permission note.
    let sampleDevices = [
        RecordingAudioInputDevice(id: "built-in", name: "MacBook Pro Microphone", isDefault: true),
        RecordingAudioInputDevice(id: "usb-mic", name: "Studio USB Mic", isDefault: false),
    ]

    do {
        var pickedDevice: String??
        let defaultSelectedMenu = NSHostingMenu(rootView: RecordingToolbarMicMenuContent(
            availability: .notDetermined,
            selectedDeviceID: nil,
            devices: sampleDevices,
            onSelectDevice: { pickedDevice = $0 }
        ))
        defaultSelectedMenu.update()

        let nonSeparators = defaultSelectedMenu.items.filter { !$0.isSeparatorItem }
        check(nonSeparators.allSatisfy(\.isEnabled), "#80: mic menu has no washed-out disabled text items")
        let deviceItems = nonSeparators.filter { !$0.isSectionHeader }
        check(
            deviceItems.map(\.title) == ["MacBook Pro Microphone (Default)", "Studio USB Mic"],
            "#80: mic menu lists each device once without a duplicate System Default row"
        )
        check(deviceItems.filter { $0.state == .on }.map(\.title) == ["MacBook Pro Microphone (Default)"], "#80: default device is checked when selectedDeviceID is nil")

        let permissionHeader = nonSeparators.first(where: { $0.title == RecordingToolbarMicMenuContent.permissionNote })
        check(permissionHeader?.isSectionHeader == true && permissionHeader?.isEnabled == true, "#80: mic permission note renders as readable native section header")

        if let usbItem = deviceItems.first(where: { $0.title == "Studio USB Mic" }) {
            triggerMenuItem(usbItem)
        }
        check(pickedDevice == .some("usb-mic"), "#80: selecting non-default mic passes its device ID")

        var resetToDefault: String??
        let usbSelectedMenu = NSHostingMenu(rootView: RecordingToolbarMicMenuContent(
            availability: .available,
            selectedDeviceID: "usb-mic",
            devices: sampleDevices,
            onSelectDevice: { resetToDefault = $0 }
        ))
        usbSelectedMenu.update()
        let usbNonSeparators = usbSelectedMenu.items.filter { !$0.isSeparatorItem }
        check(usbNonSeparators.filter { $0.state == .on }.map(\.title) == ["Studio USB Mic"], "#80: explicit non-default mic shows checkmark")
        check(usbNonSeparators.first(where: { $0.title == RecordingToolbarMicMenuContent.permissionNote }) == nil, "#80: permission note hidden once microphone access is authorized")
        if let defaultItem = usbNonSeparators.first(where: { $0.title == "MacBook Pro Microphone (Default)" }) {
            triggerMenuItem(defaultItem)
        }
        check(resetToDefault == .some("built-in"), "#80: explicitly picking the current default mic pins its device ID")

        let emptyMenu = NSHostingMenu(rootView: RecordingToolbarMicMenuContent(
            availability: .available,
            selectedDeviceID: nil,
            devices: [],
            onSelectDevice: { _ in }
        ))
        emptyMenu.update()
        let emptyItems = emptyMenu.items.filter { !$0.isSeparatorItem }
        check(emptyItems.map(\.title) == ["System Default"] && emptyItems.first?.state == .on, "#80: empty device list falls back to checked System Default")
    }

    // 4. Microphone unavailable menu: readable native header + action subtitle (no disabled text items).
    do {
        var openedSettings = false
        let unavailableMenu = NSHostingMenu(rootView: RecordingToolbarMicUnavailableMenuContent(
            onOpenSettings: { openedSettings = true }
        ))
        unavailableMenu.update()
        let nonSeparators = unavailableMenu.items.filter { !$0.isSeparatorItem }
        check(nonSeparators.allSatisfy(\.isEnabled), "#80: mic unavailable menu has no disabled text items")
        check(nonSeparators.first(where: { $0.title == "Microphone access off" })?.isSectionHeader == true, "#80: mic unavailable header is a native section header")
        let openItem = nonSeparators.first(where: { $0.title == "Open Microphone Settings…" })
        check(openItem?.subtitle?.isEmpty == false, "#80: mic unavailable settings button carries a readable subtitle")
        if let openItem { triggerMenuItem(openItem) }
        check(openedSettings, "#80: mic unavailable settings button invokes onOpenSettings")
    }

    // 5. Toolbar horizontal stability when system audio or mic icon toggles.
    do {
        func measureToolbarWidth(_ state: RecordingToolbarState) -> Double {
            let hostingView = NSHostingView(rootView: RecordingToolbarView(state: state))
            hostingView.layoutSubtreeIfNeeded()
            return Double(hostingView.fittingSize.width)
        }

        let audioOn = RecordingToolbarState(
            mode: .area,
            isMicrophoneEnabled: false,
            microphoneAvailability: .notDetermined,
            availableMicrophones: sampleDevices,
            isSystemAudioEnabled: true,
            countdownDuration: .three,
            zoomStyle: .follow
        )
        var audioOff = audioOn
        audioOff.isSystemAudioEnabled = false

        let onWidth = measureToolbarWidth(audioOn)
        let offWidth = measureToolbarWidth(audioOff)
        check(abs(onWidth - offWidth) < 0.01, "#80: toggling system audio preserves toolbar width (\(onWidth) vs \(offWidth))")

        var micOnNotDetermined = audioOn
        micOnNotDetermined.isMicrophoneEnabled = true
        let micOnWidth = measureToolbarWidth(micOnNotDetermined)
        check(abs(onWidth - micOnWidth) < 0.01, "#80: toggling microphone icon without level bars preserves toolbar width (\(onWidth) vs \(micOnWidth))")
    }

    if let screenshotDir {
        try FileManager.default.createDirectory(at: screenshotDir, withIntermediateDirectories: true)
        try renderToolbarMenuStateScreenshots(to: screenshotDir, sampleDevices: sampleDevices)
    }
}

private func renderToolbarMenuStateScreenshots(
    to dir: URL,
    sampleDevices: [RecordingAudioInputDevice]
) throws {
    let appearances: [(suffix: String, appearance: NSAppearance.Name)] = [
        ("light", .aqua),
        ("dark", .darkAqua),
    ]

    let audioOnState = RecordingToolbarState(
        mode: .area,
        isMicrophoneEnabled: true,
        microphoneAvailability: .available,
        microphoneLevel: 0.62,
        selectedMicrophoneDeviceID: nil,
        availableMicrophones: sampleDevices,
        isSystemAudioEnabled: true,
        countdownDuration: .three,
        zoomStyle: .follow,
        showRecordingControls: true,
        hideNotifications: true,
        hideDesktopIcons: false,
        showKeyboardShortcuts: false
    )
    var audioOffState = audioOnState
    audioOffState.isSystemAudioEnabled = false

    let countdownMenu = NSHostingMenu(rootView: RecordingToolbarCountdownMenuContent(
        selection: .three,
        onSelect: { _ in }
    ))
    let optionsMenu = NSHostingMenu(rootView: RecordingToolbarOptionsMenuContent(
        zoomStyle: .follow,
        showRecordingHUD: true,
        hideNotifications: true,
        hideDesktopIcons: false,
        showKeyboardShortcuts: false,
        onSelectZoomStyle: { _ in },
        onToggleShowRecordingHUD: {},
        onToggleHideNotifications: {},
        onToggleHideDesktopIcons: {},
        onToggleShowKeyboardShortcuts: {}
    ))
    let micMenu = NSHostingMenu(rootView: RecordingToolbarMicMenuContent(
        availability: .notDetermined,
        selectedDeviceID: nil,
        devices: sampleDevices,
        onSelectDevice: { _ in }
    ))

    let countdownEntries = ToolbarMenuSnapshotEntry.capture(from: countdownMenu)
    let optionsEntries = ToolbarMenuSnapshotEntry.capture(from: optionsMenu)
    let micEntries = ToolbarMenuSnapshotEntry.capture(from: micMenu)

    for entry in appearances {
        let isDark = entry.appearance == .darkAqua
        let backdrop = LinearGradient(
            colors: isDark
                ? [Color(red: 0.12, green: 0.15, blue: 0.22), Color(red: 0.18, green: 0.16, blue: 0.28)]
                : [Color(red: 0.78, green: 0.85, blue: 0.94), Color(red: 0.88, green: 0.84, blue: 0.93)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )

        let toolbarComparison = ZStack {
            backdrop
            VStack(spacing: 18) {
                VStack(spacing: 5) {
                    Text("System Audio: On")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    RecordingToolbarView(state: audioOnState)
                        .environment(\.recordingSurfaceUsesMaterial, true)
                        .shadow(color: .black.opacity(0.22), radius: 12, y: 4)
                }

                VStack(spacing: 5) {
                    Text("System Audio: Off (identical width, zero shift)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    RecordingToolbarView(state: audioOffState)
                        .environment(\.recordingSurfaceUsesMaterial, true)
                        .shadow(color: .black.opacity(0.22), radius: 12, y: 4)
                }
            }
            .padding(20)
        }
        try renderOffscreenView(
            toolbarComparison,
            size: CGSize(width: 740, height: 196),
            appearance: entry.appearance,
            to: dir.appending(path: "toolbar-system-audio-\(entry.suffix).png")
        )

        let menusShowcase = ZStack {
            backdrop
            HStack(alignment: .top, spacing: 18) {
                ToolbarMenuSnapshotCardView(title: "Countdown", entries: countdownEntries)
                ToolbarMenuSnapshotCardView(title: "Options", entries: optionsEntries)
                ToolbarMenuSnapshotCardView(title: "Microphone", entries: micEntries)
            }
            .padding(24)
        }
        try renderOffscreenView(
            menusShowcase,
            size: CGSize(width: 960, height: 340),
            appearance: entry.appearance,
            to: dir.appending(path: "toolbar-menus-\(entry.suffix).png")
        )
    }
}

// MARK: - Issue #81 Export Sheet Polish Tests (dimensions, layout stability, size estimate, destination)

private func measureExportSheetFittingHeight(
    model: RecordingEditorModel,
    locale: Locale = Locale(identifier: "en_US")
) -> CGFloat {
    let app = NSApplication.shared
    _ = app
    let view = RecordingExportSheetView(model: model)
        .environment(\.locale, locale)
    let hostingView = NSHostingView(rootView: view)
    hostingView.frame = CGRect(x: 0, y: 0, width: RecordingExportSheetView.sheetWidth, height: 800)
    hostingView.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date.now.addingTimeInterval(0.02))
    hostingView.layoutSubtreeIfNeeded()
    return hostingView.fittingSize.height
}

private func testExportSheetIssue81(screenshotDir: URL?) throws {
    print("Test: Issue #81 — export sheet dimensions, layout stability, size estimate, destination")

    // 1. Dimension, width, and FPS formatting never inserts locale grouping separators.
    let dimensionCases: [(CGSize, String)] = [
        (CGSize(width: 2640, height: 1160), "2640×1160"),
        (CGSize(width: 1920, height: 1080), "1920×1080"),
        (CGSize(width: 3840, height: 2160), "3840×2160"),
        (CGSize(width: 800, height: 352), "800×352"),
        (CGSize(width: -10.0, height: Double.nan), "0×0"),
    ]
    for (size, expected) in dimensionCases {
        let formatted = RecordingExportFormatting.dimensions(for: size)
        check(formatted == expected, "#81: dimensions(\(size)) == \(expected) (got \(formatted))")
        check(!formatted.contains(".") && !formatted.contains(","), "#81: dimensions has no grouping separator (\(formatted))")
    }

    for width in RecordingGIFExportConfig.widthPresets {
        let label = RecordingExportFormatting.pixelWidth(width)
        check(label == "\(width) px", "#81: pixelWidth(\(width)) == \(width) px (got \(label))")
        check(!label.contains(".") && !label.contains(","), "#81: pixelWidth has no grouping separator (\(label))")
    }

    for fps in RecordingGIFExportConfig.frameRatePresets {
        let label = RecordingExportFormatting.frameRate(fps)
        check(label == "\(fps) fps", "#81: frameRate(\(fps)) == \(fps) fps (got \(label))")
        check(!label.contains(".") && !label.contains(","), "#81: frameRate has no grouping separator (\(label))")
    }

    let capNotice = RecordingExportFormatting.gifDurationLimitMessage(maxSeconds: 60.0, fps: 15)
    check(capNotice.contains("60 s") && capNotice.contains("15 fps"), "#81: GIF duration limit message formats cleanly")

    // 2. Metadata-only size estimation matches real-device measurements and behaves monotonically.
    let realClipSize = CGSize(width: 2640, height: 1160)
    let realClipDuration = 29.8
    let mp4H264SourceBytes = RecordingExportSizeEstimator.estimatedMP4Bytes(
        codec: .h264,
        outputSize: realClipSize,
        frameRate: 60,
        duration: realClipDuration,
        hasAudioTrack: false
    )
    check(
        (25_000_000...35_000_000).contains(mp4H264SourceBytes),
        "#81: 29.8s 2640×1160 H.264 Source estimate stays near 29.7 MB measured (got \(mp4H264SourceBytes))"
    )

    let mp4H264SourceAudioBytes = RecordingExportSizeEstimator.estimatedMP4Bytes(
        codec: .h264,
        outputSize: realClipSize,
        frameRate: 60,
        duration: realClipDuration,
        hasAudioTrack: true
    )
    check(mp4H264SourceAudioBytes > mp4H264SourceBytes, "#81: audio track increases MP4 estimate")

    let mp4HEVCSourceBytes = RecordingExportSizeEstimator.estimatedMP4Bytes(
        codec: .hevc,
        outputSize: realClipSize,
        frameRate: 60,
        duration: realClipDuration,
        hasAudioTrack: false
    )
    check(mp4HEVCSourceBytes > 0 && mp4HEVCSourceBytes < mp4H264SourceBytes, "#81: HEVC estimate is smaller than H.264")

    let mp4H2641080pBytes = RecordingExportSizeEstimator.estimatedMP4Bytes(
        codec: .h264,
        outputSize: RecordingExportResolution.p1080.outputSize(for: realClipSize),
        frameRate: 60,
        duration: realClipDuration,
        hasAudioTrack: false
    )
    check(mp4H2641080pBytes > 0 && mp4H2641080pBytes < mp4H264SourceBytes, "#81: 1080p estimate is smaller than Source")

    let gifDefaultBytes = RecordingExportSizeEstimator.estimatedGIFBytes(
        config: .default,
        sourceSize: realClipSize,
        duration: realClipDuration
    )
    check(
        (9_500_000...14_000_000).contains(gifDefaultBytes),
        "#81: 29.8s 800px 12fps GIF estimate stays near 11.6 MB measured (got \(gifDefaultBytes))"
    )

    let gifSmallBytes = RecordingExportSizeEstimator.estimatedGIFBytes(
        config: RecordingGIFExportConfig(maxWidth: 480, frameRate: 10, loopCount: 0),
        sourceSize: realClipSize,
        duration: realClipDuration
    )
    let gifLargeBytes = RecordingExportSizeEstimator.estimatedGIFBytes(
        config: RecordingGIFExportConfig(maxWidth: 1080, frameRate: 20, loopCount: 0),
        sourceSize: realClipSize,
        duration: realClipDuration
    )
    check(gifSmallBytes > 0 && gifSmallBytes < gifDefaultBytes && gifDefaultBytes < gifLargeBytes, "#81: GIF estimate scales monotonically with width and fps")

    check(
        RecordingExportSizeEstimator.estimatedMP4Bytes(
            codec: .h264, outputSize: realClipSize, frameRate: 60, duration: 0, hasAudioTrack: false
        ) == 0,
        "#81: zero duration returns 0 MP4 bytes"
    )
    check(
        RecordingExportSizeEstimator.estimatedGIFBytes(
            config: .default, sourceSize: realClipSize, duration: .nan
        ) == 0,
        "#81: NaN duration returns 0 GIF bytes"
    )
    check(
        RecordingExportFormatting.estimatedFileSize(bytes: 0) == "—",
        "#81: zero estimated bytes formats as em dash"
    )

    for localeID in ["en_US", "id_ID", "de_DE"] {
        let locale = Locale(identifier: localeID)
        let mp4Label = RecordingExportFormatting.estimatedFileSize(bytes: mp4H264SourceBytes, locale: locale)
        let gifLabel = RecordingExportFormatting.estimatedFileSize(bytes: gifDefaultBytes, locale: locale)
        check(mp4Label.hasPrefix("About "), "#81: MP4 size label uses 'About' in \(localeID) (got \(mp4Label))")
        check(gifLabel.hasPrefix("About "), "#81: GIF size label uses 'About' in \(localeID) (got \(gifLabel))")
    }

    // 3. Destination prediction is collision-safe for both MP4 and GIF.
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-issue81-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let masterURL = tempDir.appending(path: "Product Demo.mp4")
    let model = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: false)
    model.configureForTesting(duration: realClipDuration, sourceSize: realClipSize)
    defer { model.tearDown() }

    check(
        model.predictedExportURL(for: .mp4).lastPathComponent == "Product Demo (zoomed).mp4",
        "#81: fresh MP4 destination uses (zoomed).mp4"
    )
    check(
        model.predictedExportURL(for: .gif).lastPathComponent == "Product Demo.gif",
        "#81: fresh GIF destination uses .gif"
    )

    try Data().write(to: tempDir.appending(path: "Product Demo (zoomed).mp4"))
    try Data().write(to: tempDir.appending(path: "Product Demo.gif"))
    check(
        model.predictedExportURL(for: .mp4).lastPathComponent == "Product Demo (zoomed) 2.mp4",
        "#81: collision-safe MP4 destination increments suffix"
    )
    check(
        model.predictedExportURL(for: .gif).lastPathComponent == "Product Demo 2.gif",
        "#81: collision-safe GIF destination increments suffix"
    )

    // 4. Switching MP4 <-> GIF keeps exact sheet height across short, long, and over-cap clips and locales.
    for duration in [10.0, 29.8, 70.0] {
        let layoutModel = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: false)
        layoutModel.configureForTesting(duration: duration, sourceSize: realClipSize)
        defer { layoutModel.tearDown() }

        for localeID in ["en_US", "id_ID", "de_DE"] {
            let locale = Locale(identifier: localeID)
            layoutModel.exportFormat = .mp4
            let mp4Height = measureExportSheetFittingHeight(model: layoutModel, locale: locale)
            layoutModel.exportFormat = .gif
            let gifHeight = measureExportSheetFittingHeight(model: layoutModel, locale: locale)
            check(
                abs(mp4Height - gifHeight) < 0.5,
                "#81: sheet height stable on MP4<->GIF switch at \(duration)s in \(localeID) (MP4=\(mp4Height), GIF=\(gifHeight))"
            )
        }
    }

    // 5. Offscreen screenshots (MP4 + GIF, light + dark) using realistic neutral data.
    guard let screenshotDir else { return }
    try fm.createDirectory(at: screenshotDir, withIntermediateDirectories: true)

    let displayMasterURL = URL.homeDirectory
        .appending(path: "Movies/Product Demo/MacSnap Recording 2026-12-06 at 14.20.05.mp4")
    let snapModel = RecordingEditorModel(masterVideoURL: displayMasterURL, persistsToDisk: false)
    snapModel.configureForTesting(duration: realClipDuration, sourceSize: realClipSize)
    defer { snapModel.tearDown() }

    snapModel.exportFormat = .mp4
    let measuredHeight = ceil(measureExportSheetFittingHeight(model: snapModel, locale: Locale(identifier: "en_US")))
    let sheetSize = CGSize(width: RecordingExportSheetView.sheetWidth, height: measuredHeight)

    let variants: [(format: RecordingExportFormat, appearance: NSAppearance.Name, filename: String)] = [
        (.mp4, .aqua, "01-export-sheet-mp4-light.png"),
        (.mp4, .darkAqua, "02-export-sheet-mp4-dark.png"),
        (.gif, .aqua, "03-export-sheet-gif-light.png"),
        (.gif, .darkAqua, "04-export-sheet-gif-dark.png"),
    ]
    for variant in variants {
        snapModel.exportFormat = variant.format
        let view = RecordingExportSheetView(model: snapModel)
            .environment(\.locale, Locale(identifier: "en_US"))
            .background(Color(nsColor: .windowBackgroundColor))
        try renderOffscreenView(
            view,
            size: sheetSize,
            appearance: variant.appearance,
            to: screenshotDir.appending(path: variant.filename)
        )
    }
    print("  Saved 4 #81 export sheet screenshots to \(screenshotDir.path(percentEncoded: false))")
}

// MARK: - Issue #79: Post-stop card Esc routing, stable layout, confirm before cancelling export

private func makePostStopPreviewThumbnail() -> NSImage {
    let size = NSSize(width: 696, height: 392)
    let image = NSImage(size: size)
    image.lockFocus()
    defer { image.unlockFocus() }

    let bounds = NSRect(origin: .zero, size: size)
    let gradient = NSGradient(
        starting: NSColor(calibratedRed: 0.16, green: 0.24, blue: 0.42, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.30, green: 0.44, blue: 0.64, alpha: 1.0)
    )
    gradient?.draw(in: bounds, angle: -35)

    // Neutral document window inside the simulated screen capture.
    let windowRect = NSRect(x: 72, y: 46, width: 552, height: 300)
    let windowPath = NSBezierPath(roundedRect: windowRect, xRadius: 12, yRadius: 12)
    NSColor(calibratedWhite: 0.97, alpha: 0.96).setFill()
    windowPath.fill()

    let titleBarRect = NSRect(x: windowRect.minX, y: windowRect.maxY - 32, width: windowRect.width, height: 32)
    NSColor(calibratedWhite: 0.91, alpha: 1.0).setFill()
    NSBezierPath(roundedRect: titleBarRect, xRadius: 12, yRadius: 12).fill()

    let dotColors: [NSColor] = [
        NSColor(calibratedRed: 0.95, green: 0.36, blue: 0.33, alpha: 1.0),
        NSColor(calibratedRed: 0.96, green: 0.74, blue: 0.25, alpha: 1.0),
        NSColor(calibratedRed: 0.27, green: 0.78, blue: 0.34, alpha: 1.0),
    ]
    for (index, color) in dotColors.enumerated() {
        color.setFill()
        let dotRect = NSRect(x: windowRect.minX + 14 + Double(index) * 16, y: windowRect.maxY - 21, width: 10, height: 10)
        NSBezierPath(ovalIn: dotRect).fill()
    }

    // Neutral chart/content blocks inside the mock window.
    NSColor(calibratedRed: 0.22, green: 0.48, blue: 0.88, alpha: 0.20).setFill()
    NSBezierPath(roundedRect: NSRect(x: windowRect.minX + 24, y: windowRect.minY + 184, width: 220, height: 54), xRadius: 8, yRadius: 8).fill()
    NSColor(calibratedWhite: 0.84, alpha: 1.0).setFill()
    for row in 0..<4 {
        let y = windowRect.minY + 34 + Double(row) * 32
        let width = row == 3 ? 320.0 : 480.0
        NSBezierPath(roundedRect: NSRect(x: windowRect.minX + 24, y: y, width: width, height: 14), xRadius: 5, yRadius: 5).fill()
    }
    return image
}

private func testPostStopCardIssue79(screenshotDir: URL?) async throws {
    print("Running testPostStopCardIssue79...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-poststop-79-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    // 1. Esc routing: popover open -> closes ONLY the popover; card stays open until second Esc.
    do {
        var dismissedCount = 0
        let sampleURL = tempDir.appending(path: "MacSnap Recording 2026-12-06 at 19.25.22.mp4")
        let model = RecordingPostStopModel(
            masterVideoURL: sampleURL,
            eventLog: nil,
            defaultConfig: .default,
            notify: { _, _ in },
            shouldShowCompletionNotification: { false },
            onDismiss: { dismissedCount += 1 }
        )

        check(model.allowsCardCancelShortcut, "#79: card cancel shortcut active when no popover is open")

        model.isShowingExportOptions = true
        check(!model.allowsCardCancelShortcut, "#79: card cancel shortcut disabled while export-options popover is open")

        let panel = RecordingPostStopPanel(
            contentRect: CGRect(x: 0, y: 0, width: 360, height: 340),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.shouldInterceptEscape = { [weak model] in
            guard let model else { return false }
            return model.isShowingExportOptions || model.pendingAction != nil
        }
        panel.onEscape = { [weak model] in
            model?.handleEscape()
        }

        if let escEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false,
            keyCode: 53
        ) {
            check(RecordingPostStopPanel.isPlainEscapeEvent(escEvent), "#79: plain Escape event detected")
            let handled = panel.performKeyEquivalent(with: escEvent)
            check(handled, "#79: panel intercepts Escape while export-options popover is open")
        }
        if let cmdEscEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false,
            keyCode: 53
        ) {
            check(!RecordingPostStopPanel.isPlainEscapeEvent(cmdEscEvent), "#79: Cmd+Esc is not treated as plain Escape")
        }

        check(!model.isShowingExportOptions, "#79: first Esc closes export-options popover")
        check(dismissedCount == 0, "#79: first Esc while popover is open must NOT dismiss the card")
        check(model.allowsCardCancelShortcut, "#79: card cancel shortcut re-enables after popover closes")

        model.handleEscape()
        check(dismissedCount == 1, "#79: second Esc (no popover open) dismisses the card")
    }

    // 2. Confirm-on-close while exporting: X, Esc, Cancel, Keep Original, Edit, Move to Trash never silently cancel.
    do {
        let masterURL = tempDir.appending(path: "Quarterly report.mp4")
        let exportedURL = tempDir.appending(path: "Quarterly report (zoomed).mp4")
        let entered = Mutex<Bool>(false)
        let cancelled = Mutex<Bool>(false)
        let continuation = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let notifications = Mutex<[(String, String)]>([])

        let runner: RecordingPostStopModel.ExportRunner = { _, _, _, _, _, onProgress in
            onProgress(0.42)
            entered.withLock { $0 = true }
            await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    continuation.withLock { $0 = cont }
                }
            } onCancel: {
                cancelled.withLock { $0 = true }
                continuation.withLock { slot in
                    let cont = slot
                    slot = nil
                    return cont
                }?.resume()
            }
            try Task.checkCancellation()
            onProgress(1.0)
            return RecordingExportResult(
                outputURL: exportedURL,
                outputSize: CGSize(width: 1280, height: 720),
                duration: 29.0,
                segmentCount: 1
            )
        }

        let controller = RecordingPostStopController(panelBuilder: { _ in nil })
        controller.present(
            masterVideoURL: masterURL,
            eventLog: nil,
            autoStartExport: true,
            defaultConfig: .default,
            exportRunner: runner
        ) { title, body in
            notifications.withLock { $0.append((title, body)) }
        }

        while !entered.withLock({ $0 }) {
            await Task.yield()
        }
        guard let activeModel = controller.model else {
            check(false, "#79: controller should have active model")
            return
        }

        // Clicking X asks first and keeps exporting.
        activeModel.dismiss()
        check(activeModel.pendingAction == .dismiss, "#79: X while exporting requests confirmation")
        check(activeModel.phase.isExporting, "#79: X while exporting does not cancel export")
        check(!cancelled.withLock({ $0 }), "#79: export task stays alive during confirmation")
        check(controller.model === activeModel, "#79: card stays open while confirming")
        check(!activeModel.allowsCardCancelShortcut, "#79: card cancel shortcut disabled while confirmation is open")

        // Pressing Esc while confirmation is open dismisses ONLY the confirmation.
        activeModel.handleEscape()
        check(activeModel.pendingAction == nil, "#79: Esc closes confirmation without cancelling export")
        check(activeModel.phase.isExporting, "#79: export still running after cancelling confirmation")

        // Pressing Esc during export asks first (never silently cancels).
        activeModel.handleEscape()
        check(activeModel.pendingAction == .dismiss, "#79: Esc while exporting opens confirmation instead of silently cancelling")
        check(!cancelled.withLock({ $0 }), "#79: Esc while exporting does not cancel export")

        // Choosing Background detaches the export so it finishes cleanly and notifies the user.
        activeModel.continueExportInBackground()
        check(controller.model == nil, "#79: Background closes the active card")
        check(controller.detachedExportCount == 1, "#79: Background moves running export to detached background list")
        check(!cancelled.withLock({ $0 }), "#79: Background does not cancel the export")

        continuation.withLock { slot in
            let cont = slot
            slot = nil
            return cont
        }?.resume()
        let bgDeadline = ContinuousClock.now + .seconds(2)
        while controller.detachedExportCount > 0 && ContinuousClock.now < bgDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        check(controller.detachedExportCount == 0, "#79: detached background export cleans up on completion")
        let posted = notifications.withLock { $0 }
        check(posted.contains(where: { $0.0 == "Auto-zoom export ready" && $0.1 == exportedURL.lastPathComponent }),
              "#79: background export posts completion notification")
    }

    // 3. Cancel button, Keep Original, Edit, and Move to Trash all require confirmation while exporting.
    do {
        let masterURL = tempDir.appending(path: "Site Manager walkthrough.mp4")
        try Data("video".utf8).write(to: masterURL)

        let entered = Mutex<Bool>(false)
        let cancelled = Mutex<Bool>(false)
        let continuation = Mutex<CheckedContinuation<Void, Never>?>(nil)
        var dismissedCount = 0
        var openedEditorURL: URL?
        var trashedURLs: [URL] = []

        let runner: RecordingPostStopModel.ExportRunner = { _, _, _, _, _, _ in
            entered.withLock { $0 = true }
            await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    continuation.withLock { $0 = cont }
                }
            } onCancel: {
                cancelled.withLock { $0 = true }
                continuation.withLock { slot in
                    let cont = slot
                    slot = nil
                    return cont
                }?.resume()
            }
            throw CancellationError()
        }

        let model = RecordingPostStopModel(
            masterVideoURL: masterURL,
            eventLog: nil,
            defaultConfig: .default,
            exportRunner: runner,
            notify: { _, _ in },
            shouldShowCompletionNotification: { false },
            onOpenEditor: { openedEditorURL = $0 },
            trashItem: { trashedURLs.append($0) },
            onDismiss: { dismissedCount += 1 }
        )
        model.startExport()
        while !entered.withLock({ $0 }) {
            await Task.yield()
        }

        model.requestCancelExport()
        check(model.pendingAction == .cancelExport && model.phase.isExporting, "#79: Cancel button confirms before stopping")
        model.cancelPendingAction()

        model.keepOriginal()
        check(model.pendingAction == .keepOriginal && dismissedCount == 0, "#79: Keep Original confirms before cancelling")
        model.cancelPendingAction()

        model.moveOriginalToTrash()
        check(model.pendingAction == .moveToTrash && trashedURLs.isEmpty && dismissedCount == 0, "#79: Move to Trash confirms before cancelling or trashing")
        model.cancelPendingAction()

        model.openInEditor()
        check(model.pendingAction == .openInEditor && openedEditorURL == nil && dismissedCount == 0, "#79: Edit confirms before cancelling")
        check(!cancelled.withLock({ $0 }), "#79: none of the guarded actions cancelled export before confirmation")

        // Confirming Edit cancels the export, dismisses, and opens the editor.
        model.confirmPendingAction()
        check(model.pendingAction == nil, "#79: confirming clears pendingAction")
        check(model.phase == .ready, "#79: confirming stops the running export")
        check(dismissedCount == 1, "#79: confirming Edit dismisses the card")
        check(openedEditorURL == masterURL, "#79: confirming Edit opens the master recording in the editor")
        check(trashedURLs.isEmpty, "#79: file was not trashed when confirming Edit")
    }

    // 4. Confirming Move to Trash stops export and trashes the file; Done state Edit opens immediately.
    do {
        let masterURL = tempDir.appending(path: "Weekly sync.mp4")
        try Data("video".utf8).write(to: masterURL)
        let entered = Mutex<Bool>(false)
        let continuation = Mutex<CheckedContinuation<Void, Never>?>(nil)
        var trashedURLs: [URL] = []
        var dismissedCount = 0

        let runner: RecordingPostStopModel.ExportRunner = { _, _, _, _, _, _ in
            entered.withLock { $0 = true }
            await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    continuation.withLock { $0 = cont }
                }
            } onCancel: {
                continuation.withLock { slot in
                    let cont = slot
                    slot = nil
                    return cont
                }?.resume()
            }
            throw CancellationError()
        }

        let model = RecordingPostStopModel(
            masterVideoURL: masterURL,
            eventLog: nil,
            defaultConfig: .default,
            exportRunner: runner,
            notify: { _, _ in },
            shouldShowCompletionNotification: { false },
            trashItem: { trashedURLs.append($0) },
            onDismiss: { dismissedCount += 1 }
        )
        model.startExport()
        while !entered.withLock({ $0 }) {
            await Task.yield()
        }
        model.moveOriginalToTrash()
        check(model.pendingAction == .moveToTrash && trashedURLs.isEmpty, "#79: trash waits for confirmation")
        model.confirmPendingAction()
        check(trashedURLs == [masterURL], "#79: confirming Move to Trash trashes recording")
        check(dismissedCount == 1, "#79: confirming Move to Trash dismisses card")

        // Done state offers immediate Edit without confirmation.
        var openedFromDone: URL?
        var doneDismissed = 0
        let doneModel = RecordingPostStopModel(
            masterVideoURL: masterURL,
            eventLog: nil,
            defaultConfig: .default,
            notify: { _, _ in },
            shouldShowCompletionNotification: { false },
            onOpenEditor: { openedFromDone = $0 },
            onDismiss: { doneDismissed += 1 }
        )
        doneModel.configureForPreview(
            phase: .completed(
                RecordingExportResult(
                    outputURL: tempDir.appending(path: "Weekly sync (zoomed).mp4"),
                    outputSize: CGSize(width: 1920, height: 1080),
                    duration: 29.0,
                    segmentCount: 2
                )
            )
        )
        doneModel.openInEditor()
        check(doneModel.pendingAction == nil, "#79: Done state Edit does not prompt for export cancel")
        check(openedFromDone == masterURL && doneDismissed == 1, "#79: Done state Edit opens editor and dismisses card")
    }

    // 5. Copy: readable date/time title for auto-generated names, custom titles preserved, natural meta line.
    do {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let enUS = Locale(identifier: "en_US")
        let autoURL = tempDir.appending(path: "MacSnap Recording 2026-12-06 at 19.25.22.mp4")
        let autoTitle = RecordingPostStopModel.displayTitle(for: autoURL, locale: enUS, calendar: calendar)
        check(autoTitle.hasPrefix("Recording · Dec 6"), "#79: auto-generated title formats readable date/time (got '\(autoTitle)')")
        check(!autoTitle.contains("MacSnap Recording"), "#79: auto-generated title drops redundant MacSnap Recording prefix")

        var islamic = Calendar(identifier: .islamicUmmAlQura)
        islamic.timeZone = calendar.timeZone
        let stem = "MacSnap Recording 2026-12-06 at 19.25.22"
        check(
            RecordingFileNaming.autoGeneratedTimestamp(from: stem, calendar: islamic)?.date
                == RecordingFileNaming.autoGeneratedTimestamp(from: stem, calendar: calendar)?.date,
            "#79: filename timestamps parse as Gregorian whatever the user's calendar"
        )

        let dupURL = tempDir.appending(path: "MacSnap Recording 2026-12-06 at 19.25.22 2.mp4")
        let dupTitle = RecordingPostStopModel.displayTitle(for: dupURL, locale: enUS, calendar: calendar)
        check(dupTitle.hasSuffix("(2)"), "#79: collision index preserved cleanly (got '\(dupTitle)')")

        let customURL = tempDir.appending(path: "Quarterly report.mp4")
        check(RecordingPostStopModel.displayTitle(for: customURL, locale: enUS, calendar: calendar) == "Quarterly report",
              "#79: custom filename preserved unchanged")

        let metaModel = RecordingPostStopModel(
            masterVideoURL: autoURL,
            eventLog: nil,
            defaultConfig: .default,
            notify: { _, _ in },
            shouldShowCompletionNotification: { false },
            onDismiss: {}
        )
        metaModel.zoomStyle = .follow
        metaModel.configureForPreview(phase: .ready, durationSeconds: 29, detectedSegmentCount: 1)
        check(metaModel.metaText == "0:29 · 1 zoom · Follow cursor",
              "#79: meta line reads naturally for 1 zoom + follow (got '\(metaModel.metaText)')")

        metaModel.zoomStyle = .clicks
        metaModel.configureForPreview(phase: .ready, durationSeconds: 29, detectedSegmentCount: 3)
        check(metaModel.metaText == "0:29 · 3 zooms · Clicks only",
              "#79: meta line reads naturally for multiple zooms + clicks (got '\(metaModel.metaText)')")

        metaModel.configureForPreview(phase: .ready, durationSeconds: 29, detectedSegmentCount: 0)
        check(metaModel.metaText == "0:29 · Cursor only",
              "#79: meta line reads naturally for cursor-only recording (got '\(metaModel.metaText)')")

        metaModel.configureForPreview(phase: .ready, durationSeconds: 29, detectedSegmentCount: 0, eventLogWarning: "Missing")
        check(metaModel.metaText == "0:29 · No zoom data",
              "#79: meta line reads naturally when event log is missing (got '\(metaModel.metaText)')")

        metaModel.configureForPreview(phase: .eventLogError("Unreadable"), durationSeconds: 29, detectedSegmentCount: 0)
        check(metaModel.metaText == "0:29 · Zoom data unreadable",
              "#79: meta line reads naturally for event log error (got '\(metaModel.metaText)')")
    }

    // 6. Stable layout across every phase (ready, hover, warning, exporting, confirm-close, done, failed, eventLogError) + screenshots.
    do {
        let previewThumb = makePostStopPreviewThumbnail()
        let sampleURL = tempDir.appending(path: "MacSnap Recording 2026-12-06 at 19.25.22.mp4")
        let exportedURL = tempDir.appending(path: "MacSnap Recording 2026-12-06 at 19.25.22 (zoomed).mp4")
        let sampleResult = RecordingExportResult(
            outputURL: exportedURL,
            outputSize: CGSize(width: 1920, height: 1080),
            duration: 29.0,
            segmentCount: 2
        )

        struct PhaseFixture {
            let slug: String
            let phase: RecordingPostStopPhase
            let hovering: Bool
            let warning: String?
            let pendingAction: RecordingPostStopPendingAction?
            let segments: Int?
        }

        let fixtures: [PhaseFixture] = [
            PhaseFixture(slug: "ready", phase: .ready, hovering: true, warning: nil, pendingAction: nil, segments: 1),
            PhaseFixture(slug: "ready-idle", phase: .ready, hovering: false, warning: nil, pendingAction: nil, segments: 1),
            PhaseFixture(slug: "ready-warning", phase: .ready, hovering: false, warning: "Cursor and zoom data wasn’t found — export will omit cursor and auto-zoom.", pendingAction: nil, segments: 0),
            PhaseFixture(slug: "exporting", phase: .exporting(progress: 0.42), hovering: true, warning: nil, pendingAction: nil, segments: 1),
            PhaseFixture(slug: "confirm-close", phase: .exporting(progress: 0.42), hovering: true, warning: nil, pendingAction: .dismiss, segments: 1),
            PhaseFixture(slug: "confirm-cancel", phase: .exporting(progress: 0.42), hovering: true, warning: nil, pendingAction: .cancelExport, segments: 1),
            PhaseFixture(slug: "done", phase: .completed(sampleResult), hovering: true, warning: nil, pendingAction: nil, segments: 2),
            PhaseFixture(slug: "failed", phase: .failed("Not enough disk space to save the exported recording."), hovering: true, warning: nil, pendingAction: nil, segments: 1),
            PhaseFixture(slug: "event-log-error", phase: .eventLogError("The cursor & zoom data file is corrupted."), hovering: true, warning: nil, pendingAction: nil, segments: 0),
        ]

        var baselineHeight: Double?
        let visibleBounds = CGRect(x: 12, y: 12, width: 1446, height: 899)
        let anchor = CGPoint(x: 1450, y: 20)

        for fixture in fixtures {
            let model = RecordingPostStopModel(
                masterVideoURL: sampleURL,
                eventLog: nil,
                defaultConfig: .default,
                notify: { _, _ in },
                shouldShowCompletionNotification: { false },
                onDismiss: {}
            )
            model.configureForPreview(
                phase: fixture.phase,
                durationSeconds: 29,
                detectedSegmentCount: fixture.segments,
                eventLogWarning: fixture.warning,
                pendingAction: fixture.pendingAction,
                thumbnail: previewThumb
            )
            let view = RecordingPostStopView(
                model: model,
                tracksPointer: false,
                isHovering: fixture.hovering,
                loadsMediaOnAppear: false
            )
            .environment(\.recordingSurfaceUsesMaterial, true)

            let hosting = NSHostingView(rootView: view)
            hosting.layoutSubtreeIfNeeded()
            let size = hosting.fittingSize
            checkApprox(Double(size.width), RecordingPostStopView.cardWidth, tolerance: 0.5,
                        "#79: \(fixture.slug) width stays \(RecordingPostStopView.cardWidth)pt (got \(size.width))")
            if let baselineHeight {
                checkApprox(Double(size.height), baselineHeight, tolerance: 0.5,
                            "#79: \(fixture.slug) height (\(size.height)pt) matches baseline (\(baselineHeight)pt) with zero layout jump")
            } else {
                baselineHeight = Double(size.height)
            }

            let origin = RecordingPostStopPanel.pinnedOrigin(size: size, bottomRight: anchor, bounds: visibleBounds)
            let rect = CGRect(origin: origin, size: size)
            check(visibleBounds.contains(rect),
                  "#79: \(fixture.slug) card frame \(rect) stays clamped inside visibleFrame \(visibleBounds)")
        }

        if let dir = screenshotDir {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let screenshotSlugs: Set<String> = ["ready", "exporting", "confirm-close", "done", "failed"]
            let appearances: [(suffix: String, appearance: NSAppearance.Name, backdrop: Color)] = [
                ("light", .aqua, Color(nsColor: NSColor(calibratedWhite: 0.90, alpha: 1.0))),
                ("dark", .darkAqua, Color(nsColor: NSColor(calibratedWhite: 0.12, alpha: 1.0))),
            ]
            let cardHeight = (baselineHeight ?? 346.0).rounded(.up)
            let canvasSize = CGSize(width: RecordingPostStopView.cardWidth + 32, height: cardHeight + 32)

            for fixture in fixtures where screenshotSlugs.contains(fixture.slug) {
                for entry in appearances {
                    let model = RecordingPostStopModel(
                        masterVideoURL: sampleURL,
                        eventLog: nil,
                        defaultConfig: .default,
                        notify: { _, _ in },
                        shouldShowCompletionNotification: { false },
                        onDismiss: {}
                    )
                    model.configureForPreview(
                        phase: fixture.phase,
                        durationSeconds: 29,
                        detectedSegmentCount: fixture.segments,
                        eventLogWarning: fixture.warning,
                        pendingAction: fixture.pendingAction,
                        thumbnail: previewThumb
                    )
                    let card = ZStack {
                        entry.backdrop
                        RecordingPostStopView(
                            model: model,
                            tracksPointer: false,
                            isHovering: fixture.hovering,
                            loadsMediaOnAppear: false
                        )
                        .environment(\.recordingSurfaceUsesMaterial, true)
                    }
                    try renderOffscreenView(
                        card,
                        size: canvasSize,
                        appearance: entry.appearance,
                        to: dir.appending(path: "post-stop-\(fixture.slug)-\(entry.suffix).png")
                    )
                }
            }
        }
    }
}

private func testZoomSegmentEditingIssue77() throws {
    print("Running testZoomSegmentEditingIssue77...")

    // 1. Hit-testing across 3 segments at distinct offsets along the track.
    do {
        let trackWidth = 600.0
        let totalDuration = 12.0
        let segA = ZoomSegment(startTime: 1.0, endTime: 2.5, zoomLevel: 1.8, focus: .center, source: .click)
        let segB = ZoomSegment(startTime: 4.5, endTime: 7.0, zoomLevel: 2.0, focus: .center, source: .manual)
        let segC = ZoomSegment(startTime: 9.0, endTime: 11.0, zoomLevel: 1.7, focus: .center, source: .typing)
        let segments = [segA, segB, segC]

        let frameA = RecordingZoomTrackGeometry.blockFrame(for: segA, trackWidth: trackWidth, totalDuration: totalDuration)
        let frameB = RecordingZoomTrackGeometry.blockFrame(for: segB, trackWidth: trackWidth, totalDuration: totalDuration)
        let frameC = RecordingZoomTrackGeometry.blockFrame(for: segC, trackWidth: trackWidth, totalDuration: totalDuration)

        checkApprox(frameA.minX, 50.0, "#77: segment A starts at x=50")
        checkApprox(frameA.width, 75.0, "#77: segment A width is 75")
        checkApprox(frameB.minX, 225.0, "#77: segment B starts at x=225")
        checkApprox(frameB.width, 125.0, "#77: segment B width is 125")
        checkApprox(frameC.minX, 450.0, "#77: segment C starts at x=450")
        checkApprox(frameC.width, 100.0, "#77: segment C width is 100")

        // Empty track start must never hit a later segment.
        check(
            RecordingZoomTrackGeometry.hitTest(x: 10.0, segments: segments, trackWidth: trackWidth, totalDuration: totalDuration) == nil,
            "#77: tap at empty track start hits no segment"
        )
        check(
            RecordingZoomTrackGeometry.hitTest(x: 49.0, segments: segments, trackWidth: trackWidth, totalDuration: totalDuration) == nil,
            "#77: tap just before segment A hits no segment"
        )

        // Each segment body and resize edge resolves to the block drawn under the pointer.
        check(
            RecordingZoomTrackGeometry.hitTest(x: 85.0, segments: segments, trackWidth: trackWidth, totalDuration: totalDuration) == .body(segA.id),
            "#77: tap over segment A hits segment A"
        )
        check(
            RecordingZoomTrackGeometry.hitTest(x: 52.0, segments: segments, trackWidth: trackWidth, totalDuration: totalDuration) == .leadingResize(segA.id),
            "#77: tap on segment A leading edge hits segment A leading resize"
        )
        check(
            RecordingZoomTrackGeometry.hitTest(x: 123.0, segments: segments, trackWidth: trackWidth, totalDuration: totalDuration) == .trailingResize(segA.id),
            "#77: tap on segment A trailing edge hits segment A trailing resize"
        )
        check(
            RecordingZoomTrackGeometry.hitTest(x: 175.0, segments: segments, trackWidth: trackWidth, totalDuration: totalDuration) == nil,
            "#77: tap in gap between A and B hits no segment"
        )
        check(
            RecordingZoomTrackGeometry.hitTest(x: 280.0, segments: segments, trackWidth: trackWidth, totalDuration: totalDuration) == .body(segB.id),
            "#77: tap over segment B hits segment B"
        )
        check(
            RecordingZoomTrackGeometry.hitTest(x: 228.0, segments: segments, trackWidth: trackWidth, totalDuration: totalDuration) == .leadingResize(segB.id),
            "#77: tap on segment B leading edge hits segment B leading resize"
        )
        check(
            RecordingZoomTrackGeometry.hitTest(x: 347.0, segments: segments, trackWidth: trackWidth, totalDuration: totalDuration) == .trailingResize(segB.id),
            "#77: tap on segment B trailing edge hits segment B trailing resize"
        )
        check(
            RecordingZoomTrackGeometry.hitTest(x: 400.0, segments: segments, trackWidth: trackWidth, totalDuration: totalDuration) == nil,
            "#77: tap in gap between B and C hits no segment"
        )
        check(
            RecordingZoomTrackGeometry.hitTest(x: 500.0, segments: segments, trackWidth: trackWidth, totalDuration: totalDuration) == .body(segC.id),
            "#77: tap over segment C hits segment C"
        )
        check(
            RecordingZoomTrackGeometry.hitTest(x: 580.0, segments: segments, trackWidth: trackWidth, totalDuration: totalDuration) == nil,
            "#77: tap after segment C hits no segment"
        )

        // Minimum-width block near the end stays clamped inside 0...trackWidth and retains a draggable body.
        let tailSeg = ZoomSegment(startTime: 59.65, endTime: 60.0, zoomLevel: 1.8, focus: .center, source: .manual)
        let tailFrame = RecordingZoomTrackGeometry.blockFrame(for: tailSeg, trackWidth: 600.0, totalDuration: 60.0)
        checkApprox(tailFrame.width, RecordingZoomTrackGeometry.minimumBlockWidth, "#77: short tail block uses minimum width")
        check(tailFrame.maxX <= 600.0 + 1e-9, "#77: short tail block stays within track bounds")
        let tailMid = tailFrame.minX + tailFrame.width * 0.5
        check(
            RecordingZoomTrackGeometry.hitTest(x: tailMid, segments: [tailSeg], trackWidth: 600.0, totalDuration: 60.0) == .body(tailSeg.id),
            "#77: minimum-width block keeps a draggable body region"
        )
    }

    // 2. Auto-Detect preserves manual and user-edited segments and is undoable.
    do {
        let fixturesDir = recordingFixturesDirectory()
        let logData = try Data(contentsOf: fixturesDir.appending(path: "topbar-hover-nav-26s.events.json"))
        let log = try RecordingEventLog.decodeJSON(logData)
        let duration = log.video.duration
        let sourceSize = CGSize(width: log.video.width, height: log.video.height)
        let masterURL = FileManager.default.temporaryDirectory.appending(path: "macsnap-issue77-autodetect-\(UUID().uuidString).mp4")

        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let model = RecordingEditorModel(masterVideoURL: masterURL, defaultConfig: .default, persistsToDisk: false)
        defer { model.tearDown(undoManager: undoManager) }
        model.configureForTesting(duration: duration, sourceSize: sourceSize, eventLog: log)

        // Add a manual segment and edit one auto segment; delete another unedited auto segment.
        model.seek(to: duration - 0.6)
        guard let manual = model.addSegmentAtPlayhead(undoManager: undoManager),
              let firstAuto = model.project.segments.first(where: { !$0.isKeptOnReplan }) else {
            check(false, "#77: need manual and auto segments for Auto-Detect test")
            return
        }
        model.setSegmentZoomLevel(2.5, for: firstAuto.id, undoManager: undoManager)
        guard let editedAuto = model.project.segments.first(where: { $0.id == firstAuto.id }) else {
            check(false, "#77: edited auto segment should remain present")
            return
        }
        if let removableAuto = model.project.segments.first(where: { !$0.isKeptOnReplan }) {
            model.deleteSegment(id: removableAuto.id, undoManager: undoManager)
        }
        let beforeAutoDetect = model.project
        model.selectSegment(manual.id)

        model.autoDetectSegments(undoManager: undoManager)
        let afterAutoDetect = model.project
        check(afterAutoDetect.segments.contains(manual), "#77: Auto-Detect keeps manually added segment unchanged")
        check(afterAutoDetect.segments.contains(editedAuto), "#77: Auto-Detect keeps user-edited auto segment unchanged")
        check(model.selectedSegmentID == manual.id, "#77: Auto-Detect keeps selection on preserved manual segment")
        check(
            afterAutoDetect.segments.contains(where: { !$0.isKeptOnReplan }),
            "#77: Auto-Detect restores fresh auto segments in remaining gaps"
        )
        check(
            !afterAutoDetect.segments.indices.dropFirst().contains { afterAutoDetect.segments[$0].startTime < afterAutoDetect.segments[$0 - 1].endTime - 1e-9 },
            "#77: Auto-Detect produces non-overlapping segments"
        )
        check(undoManager.undoActionName == "Auto-Detect Zoom Segments", "#77: Auto-Detect undo action name describes behavior (got \(undoManager.undoActionName))")

        undoManager.undo()
        check(model.project == beforeAutoDetect, "#77: Undo reverses Auto-Detect cleanly")
        undoManager.redo()
        check(model.project == afterAutoDetect, "#77: Redo re-applies Auto-Detect cleanly")
    }

    // 3. Deleting the selected (non-first) segment is undoable and restores selection on undo.
    do {
        let masterURL = FileManager.default.temporaryDirectory.appending(path: "macsnap-issue77-delete-\(UUID().uuidString).mp4")
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let model = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: false)
        defer { model.tearDown(undoManager: undoManager) }

        let segA = ZoomSegment(startTime: 0.5, endTime: 2.0, zoomLevel: 1.6, focus: .center, source: .click)
        let segB = ZoomSegment(startTime: 3.0, endTime: 5.0, zoomLevel: 2.1, focus: .center, source: .manual)
        let segC = ZoomSegment(startTime: 6.5, endTime: 8.5, zoomLevel: 1.8, focus: .center, source: .typing)
        let project = RecordingEditProject(segments: [segA, segB, segC], trimRange: .full(duration: 10.0))
        model.configureForTesting(duration: 10.0, project: project)

        // No-op when nothing is selected.
        model.deleteSelectedSegment(undoManager: undoManager)
        check(model.project.segments.count == 3 && !undoManager.canUndo, "#77: Delete with no selection is a no-op")

        model.selectSegment(segB.id)
        model.deleteSelectedSegment(undoManager: undoManager)
        check(model.project.segments.map(\.id) == [segA.id, segC.id], "#77: Delete removes selected non-first segment only")
        check(model.selectedSegmentID == nil, "#77: Delete clears selection")
        check(undoManager.undoActionName == "Delete Zoom Segment", "#77: Delete registers undo action name")

        undoManager.undo()
        check(model.project.segments.map(\.id) == [segA.id, segB.id, segC.id], "#77: Undo restores deleted segment")
        check(model.selectedSegmentID == segB.id, "#77: Undo restores segment selection")

        undoManager.redo()
        check(model.project.segments.map(\.id) == [segA.id, segC.id], "#77: Redo deletes segment again")
    }

    // 4. Add Zoom moves playhead when landing away from playhead and disables when no gap exists.
    do {
        let masterURL = FileManager.default.temporaryDirectory.appending(path: "macsnap-issue77-addzoom-\(UUID().uuidString).mp4")
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let model = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: false)
        defer { model.tearDown(undoManager: undoManager) }

        let existing = ZoomSegment(startTime: 1.0, endTime: 4.0, zoomLevel: 1.8, focus: .center, source: .click)
        let project = RecordingEditProject(segments: [existing], trimRange: .full(duration: 10.0))
        model.configureForTesting(duration: 10.0, project: project)

        // Playhead inside existing segment -> new segment lands in next gap [4.0, 6.0] and playhead jumps to 4.0.
        model.seek(to: 2.0)
        check(model.canAddZoomSegment, "#77: Add Zoom enabled when gaps exist")
        let afterSeg = model.addSegmentAtPlayhead(undoManager: undoManager)
        check(afterSeg != nil, "#77: Add Zoom inserts segment in next available gap")
        if let afterSeg {
            checkApprox(afterSeg.startTime, 4.0, "#77: new segment lands at 4.0")
            checkApprox(model.currentTime, 4.0, "#77: playhead moves to new segment start when landing away from playhead")
            check(model.selectedSegmentID == afterSeg.id, "#77: new segment is selected")
        }

        // Playhead inside open gap -> new segment lands at playhead without moving it.
        model.seek(to: 7.5)
        let inGapSeg = model.addSegmentAtPlayhead(undoManager: undoManager)
        if let inGapSeg {
            checkApprox(inGapSeg.startTime, 7.5, "#77: new segment in open gap starts at playhead")
            checkApprox(model.currentTime, 7.5, "#77: playhead stays put when new segment covers it")
        }

        // Timeline completely full -> Add Zoom disabled with descriptive tooltip and returns nil.
        let fullSeg = ZoomSegment(startTime: 0.0, endTime: 6.0, zoomLevel: 1.8, focus: .center, source: .manual)
        let fullProject = RecordingEditProject(segments: [fullSeg], trimRange: .full(duration: 6.0))
        model.configureForTesting(duration: 6.0, project: fullProject)
        check(!RecordingTimelineEditor.hasAvailableSegmentGap(in: fullProject, totalDuration: 6.0), "#77: full timeline reports no available gap")
        check(!model.canAddZoomSegment, "#77: canAddZoomSegment is false when no gap exists")
        check(model.addZoomHelpText.localizedStandardContains("no room"), "#77: disabled Add Zoom tooltip explains why (got \(model.addZoomHelpText))")
        let noneAdded = model.addSegmentAtPlayhead(undoManager: undoManager)
        check(noneAdded == nil, "#77: addSegmentAtPlayhead returns nil when no gap exists")
    }
}

func testWindowActivationPolicyAndMatching() {
    check(
        WindowActivation.recordingEditorWindowID == RecordingEditorWindow.id,
        "#84: WindowActivation.recordingEditorWindowID stays in sync with RecordingEditorWindow.id"
    )
    check(
        WindowActivation.matchesWindow(identifier: "library-AppWindow-1", windowID: WindowActivation.libraryWindowID),
        "#84: matches Library scene identifier with SwiftUI suffix"
    )
    check(
        WindowActivation.matchesWindow(
            identifier: "recording-editor-AppWindow-1",
            windowID: WindowActivation.recordingEditorWindowID
        ),
        "#84: matches Recording Editor scene identifier with SwiftUI suffix"
    )
    check(
        WindowActivation.matchesWindow(
            identifier: "com_apple_SwiftUI_Settings_window-1",
            windowID: WindowActivation.settingsWindowID
        ),
        "#84: matches underscore Settings window identifier"
    )
    check(
        WindowActivation.matchesWindow(
            identifier: "com.apple.SwiftUI.Settings",
            windowID: WindowActivation.settingsWindowID
        ),
        "#84: matches dotted Settings window identifier"
    )
    check(
        !WindowActivation.matchesWindow(identifier: nil, windowID: WindowActivation.libraryWindowID),
        "#84: nil identifier does not match"
    )
    check(
        !WindowActivation.matchesWindow(identifier: "", windowID: WindowActivation.libraryWindowID),
        "#84: empty identifier does not match"
    )
    check(
        !WindowActivation.matchesWindow(identifier: "Item-0", windowID: WindowActivation.libraryWindowID),
        "#84: internal MenuBarExtra window does not match Library"
    )

    check(
        WindowActivation.isStandardWindow(
            identifier: "library-AppWindow-1",
            isNormalLevel: true,
            isPanel: false
        ),
        "#84: normal-level Library window is standard"
    )
    check(
        WindowActivation.isStandardWindow(
            identifier: "recording-editor",
            isNormalLevel: true,
            isPanel: false
        ),
        "#84: normal-level Recording Editor window is standard"
    )
    check(
        WindowActivation.isStandardWindow(
            identifier: "com_apple_SwiftUI_Settings_window-1",
            isNormalLevel: true,
            isPanel: false
        ),
        "#84: normal-level Settings window is standard"
    )
    check(
        !WindowActivation.isStandardWindow(
            identifier: "library-AppWindow-1",
            isNormalLevel: true,
            isPanel: true
        ),
        "#84: NSPanel is never treated as a standard app window"
    )
    check(
        !WindowActivation.isStandardWindow(
            identifier: "library-AppWindow-1",
            isNormalLevel: false,
            isPanel: false
        ),
        "#84: elevated-level window is not treated as a standard app window"
    )
    check(
        !WindowActivation.isStandardWindow(
            identifier: "NSStatusBarWindow",
            isNormalLevel: true,
            isPanel: false
        ),
        "#84: status bar window is not treated as a standard app window"
    )

    check(
        WindowActivation.shouldRevertToAccessory(otherOpenStandardWindowCount: 0, hasPendingActivation: false),
        "#84: reverts to accessory when last standard window closes and no activation is pending"
    )
    check(
        !WindowActivation.shouldRevertToAccessory(otherOpenStandardWindowCount: 1, hasPendingActivation: false),
        "#84: stays regular while another standard window remains open or miniaturized"
    )
    check(
        !WindowActivation.shouldRevertToAccessory(otherOpenStandardWindowCount: 0, hasPendingActivation: true),
        "#84: stays regular while another standard window activation is still in flight"
    )
}

// MARK: - Issue #82: Library Open Routing, Honest Search, Consistent Titles, Editor Switching

private func testLibraryEditorIssue82(screenshotDir: URL?) async throws {
    print("Running testLibraryEditorIssue82...")

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
    let locale = Locale(identifier: "en_GB")

    func makeDate(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        second: Int,
        in targetCalendar: Calendar = calendar
    ) throws -> Date {
        var components = DateComponents()
        components.calendar = targetCalendar
        components.timeZone = targetCalendar.timeZone
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        guard let date = targetCalendar.date(from: components) else {
            throw NSError(domain: "Issue82Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid test date"])
        }
        return date
    }

    // 1. Open routing (video -> editor, image -> default app)
    let recordingURL = URL(filePath: "/tmp/MacSnap Recording 2026-12-06 at 19.22.44.mp4")
    let secondRecordingURL = URL(filePath: "/tmp/MacSnap Recording 2026-12-06 at 19.25.22.mp4")
    let zoomedExportURL = URL(filePath: "/tmp/MacSnap Recording 2026-12-06 at 19.22.44 (zoomed).mp4")
    let screenshotURL = URL(filePath: "/tmp/MacSnap 2026-12-06 at 19.30.00.png")
    let secondScreenshotURL = URL(filePath: "/tmp/MacSnap 2026-12-06 at 19.31.00.png")

    let recordingStartDate = try makeDate(year: 2026, month: 12, day: 6, hour: 19, minute: 22, second: 44)
    let recordingEndDate = try makeDate(year: 2026, month: 12, day: 6, hour: 19, minute: 23, second: 16)
    let exportMtime = try makeDate(year: 2026, month: 12, day: 6, hour: 19, minute: 45, second: 10)

    let recordingItem = CaptureItem(
        url: recordingURL,
        fileName: recordingURL.lastPathComponent,
        modificationDate: recordingEndDate,
        fileSize: 4_800_000,
        pixelWidth: 1920,
        pixelHeight: 1080,
        isVideo: true,
        duration: 32,
        hasEventLog: true,
        ocrText: "",
        hasOCRSidecar: false
    )
    let secondRecordingItem = CaptureItem(
        url: secondRecordingURL,
        fileName: secondRecordingURL.lastPathComponent,
        modificationDate: try makeDate(year: 2026, month: 12, day: 6, hour: 19, minute: 25, second: 54),
        fileSize: 3_200_000,
        pixelWidth: 1920,
        pixelHeight: 1080,
        isVideo: true,
        duration: 32,
        hasEventLog: true,
        ocrText: "",
        hasOCRSidecar: false
    )
    let zoomedExportItem = CaptureItem(
        url: zoomedExportURL,
        fileName: zoomedExportURL.lastPathComponent,
        modificationDate: exportMtime,
        fileSize: 5_100_000,
        pixelWidth: 1920,
        pixelHeight: 1080,
        isVideo: true,
        duration: 28,
        hasEventLog: false,
        ocrText: "",
        hasOCRSidecar: false
    )
    let screenshotItem = CaptureItem(
        url: screenshotURL,
        fileName: screenshotURL.lastPathComponent,
        modificationDate: try makeDate(year: 2026, month: 12, day: 6, hour: 19, minute: 30, second: 0),
        fileSize: 420_000,
        pixelWidth: 1440,
        pixelHeight: 900,
        isVideo: false,
        ocrText: "Level 2 east side checklist",
        hasOCRSidecar: true
    )
    let secondScreenshotItem = CaptureItem(
        url: secondScreenshotURL,
        fileName: secondScreenshotURL.lastPathComponent,
        modificationDate: try makeDate(year: 2026, month: 12, day: 6, hour: 19, minute: 31, second: 0),
        fileSize: 380_000,
        pixelWidth: 1440,
        pixelHeight: 900,
        isVideo: false,
        ocrText: "",
        hasOCRSidecar: false
    )

    let videoWithoutEventsURL = URL(filePath: "/tmp/Imported Clip.mp4")
    let videoWithoutEventsItem = CaptureItem(
        url: videoWithoutEventsURL,
        fileName: videoWithoutEventsURL.lastPathComponent,
        modificationDate: recordingEndDate,
        fileSize: 2_100_000,
        pixelWidth: 1920,
        pixelHeight: 1080,
        isVideo: true,
        duration: 18,
        hasEventLog: false,
        ocrText: "",
        hasOCRSidecar: false
    )
    let zoomedExportWithSidecar = CaptureItem(
        url: zoomedExportURL,
        fileName: zoomedExportURL.lastPathComponent,
        modificationDate: exportMtime,
        isVideo: true,
        duration: 28,
        hasEventLog: true,
        ocrText: "",
        hasOCRSidecar: false
    )

    check(recordingItem.canEditInRecordingEditor, "#82: master recording with events.json is editable")
    check(!zoomedExportItem.canEditInRecordingEditor, "#82: zoomed export is not editable as a master")
    check(!zoomedExportWithSidecar.canEditInRecordingEditor, "#82: zoomed export stays non-editable even if sidecar exists")
    check(!videoWithoutEventsItem.canEditInRecordingEditor, "#82: video without events.json is not editable as a master")
    check(!screenshotItem.canEditInRecordingEditor, "#82: screenshot is not editable in Recording Editor")

    let singleVideoPlan = LibraryOpenPlan.resolve(for: [recordingItem])
    check(singleVideoPlan.editorRecordingURL == recordingURL, "#82: single master recording routes to Recording Editor")
    check(singleVideoPlan.defaultAppURLs.isEmpty, "#82: single master recording does not open in default app")

    let zoomedExportPlan = LibraryOpenPlan.resolve(for: [zoomedExportItem])
    check(zoomedExportPlan.editorRecordingURL == nil, "#82: zoomed export does not open in Recording Editor")
    check(zoomedExportPlan.defaultAppURLs == [zoomedExportURL], "#82: zoomed export opens in default app")

    let videoWithoutEventsPlan = LibraryOpenPlan.resolve(for: [videoWithoutEventsItem])
    check(videoWithoutEventsPlan.editorRecordingURL == nil, "#82: video without events.json does not open in Recording Editor")
    check(videoWithoutEventsPlan.defaultAppURLs == [videoWithoutEventsURL], "#82: video without events.json opens in default app")

    let singleImagePlan = LibraryOpenPlan.resolve(for: [screenshotItem])
    check(singleImagePlan.editorRecordingURL == nil, "#82: single image does not open Recording Editor")
    check(singleImagePlan.defaultAppURLs == [screenshotURL], "#82: single image routes to default app")

    let multiImagePlan = LibraryOpenPlan.resolve(for: [screenshotItem, secondScreenshotItem])
    check(multiImagePlan.editorRecordingURL == nil, "#82: multiple images stay in default app")
    check(multiImagePlan.defaultAppURLs == [screenshotURL, secondScreenshotURL], "#82: all selected images route to default app")

    let mixedPlan = LibraryOpenPlan.resolve(for: [screenshotItem, recordingItem])
    check(mixedPlan.editorRecordingURL == nil, "#82: mixed multi-selection routes to default app consistently")
    check(mixedPlan.defaultAppURLs == [screenshotURL, recordingURL], "#82: mixed multi-selection opens all items in default app")

    let multiVideoPlan = LibraryOpenPlan.resolve(for: [recordingItem, secondRecordingItem])
    check(multiVideoPlan.editorRecordingURL == nil, "#82: multi-recording selection does not silently open one editor")
    check(
        multiVideoPlan.defaultAppURLs == [recordingURL, secondRecordingURL],
        "#82: multi-recording selection opens all selected recordings in default app"
    )

    let emptyPlan = LibraryOpenPlan.resolve(for: [])
    check(emptyPlan.editorRecordingURL == nil && emptyPlan.defaultAppURLs.isEmpty, "#82: empty selection opens nothing")

    // 2. Recording & zoomed-export title derivation from filename start time (Gregorian parsing for all calendars)
    let parsedRaw = ParsedRecordingFileName.parse(
        fileName: "MacSnap Recording 2026-12-06 at 19.22.44.mp4",
        calendar: calendar
    )
    check(parsedRaw?.startDate == recordingStartDate, "#82: parsed start time matches filename 19.22.44")
    check(parsedRaw?.isZoomedExport == false, "#82: raw recording is not zoomed export")
    check(parsedRaw?.collisionIndex == nil, "#82: raw recording has no collision index")

    var buddhist = Calendar(identifier: .buddhist)
    buddhist.timeZone = calendar.timeZone
    var persian = Calendar(identifier: .persian)
    persian.timeZone = calendar.timeZone

    check(
        ParsedRecordingFileName.parse(
            fileName: "MacSnap Recording 2026-12-06 at 19.22.44.mp4",
            calendar: buddhist
        )?.startDate == recordingStartDate,
        "#82: Buddhist calendar parses Gregorian filename timestamp identically"
    )
    check(
        ParsedRecordingFileName.parse(
            fileName: "MacSnap Recording 2026-12-06 at 19.22.44.mp4",
            calendar: persian
        )?.startDate == recordingStartDate,
        "#82: Persian calendar parses Gregorian filename timestamp identically"
    )
    check(
        ParsedRecordingFileName.parse(
            fileName: "MacSnap Recording 2026-12-06 at 19.22.44 (zoomed).mp4",
            calendar: buddhist
        )?.startDate == recordingStartDate,
        "#82: Buddhist calendar parses zoomed-export Gregorian timestamp identically"
    )
    check(
        ParsedRecordingFileName.parse(
            fileName: "MacSnap Recording 2026-12-06 at 19.22.44 (zoomed).mp4",
            calendar: persian
        )?.startDate == recordingStartDate,
        "#82: Persian calendar parses zoomed-export Gregorian timestamp identically"
    )
    check(
        RecordingFileNaming.autoGeneratedTimestamp(
            from: "MacSnap Recording 2026-12-06 at 19.22.44",
            calendar: buddhist
        )?.date == recordingStartDate,
        "#82: RecordingFileNaming.autoGeneratedTimestamp matches Gregorian date under Buddhist calendar"
    )
    check(
        RecordingFileNaming.autoGeneratedTimestamp(
            from: "MacSnap Recording 2026-12-06 at 19.22.44",
            calendar: persian
        )?.date == recordingStartDate,
        "#82: RecordingFileNaming.autoGeneratedTimestamp matches Gregorian date under Persian calendar"
    )

    let parsedZoomed = ParsedRecordingFileName.parse(
        fileName: "MacSnap Recording 2026-12-06 at 19.22.44 (zoomed).mp4",
        calendar: calendar
    )
    check(parsedZoomed?.startDate == recordingStartDate, "#82: zoomed export parses start time from filename")
    check(parsedZoomed?.isZoomedExport == true, "#82: zoomed export flag is true")
    check(
        RecordingFileNaming.isAutoGeneratedStem("MacSnap Recording 2026-12-06 at 19.22.44 (zoomed)"),
        "#82: zoomed export stem is recognized as auto-generated"
    )
    check(
        RecordingFileNaming.isZoomedExportStem("MacSnap Recording 2026-12-06 at 19.22.44 (zoomed)"),
        "#82: auto-generated zoomed export stem recognized"
    )
    check(
        RecordingFileNaming.isZoomedExportStem("Site Manager Walkthrough (zoomed) 2"),
        "#82: custom zoomed export stem recognized"
    )
    check(
        !RecordingFileNaming.isZoomedExportStem("MacSnap Recording 2026-12-06 at 19.22.44"),
        "#82: raw recording stem is not zoomed export"
    )

    let rawTitle = recordingItem.displayTitle(locale: locale, calendar: calendar)
    let zoomedTitle = zoomedExportItem.displayTitle(locale: locale, calendar: calendar)
    check(rawTitle.hasPrefix("Recording · "), "#82: raw recording title uses 'Recording · ' style, got '\(rawTitle)'")
    check(rawTitle.contains("19:22:44"), "#82: raw recording title uses start time 19:22:44, got '\(rawTitle)'")
    check(!rawTitle.contains("19:23:16"), "#82: raw recording title does not use mtime 19:23:16, got '\(rawTitle)'")
    check(zoomedTitle.hasPrefix("Zoomed · "), "#82: zoomed export uses consistent 'Zoomed · ' style, got '\(zoomedTitle)'")
    check(zoomedTitle.contains("19:22:44"), "#82: zoomed export title uses filename start time, got '\(zoomedTitle)'")
    check(!zoomedTitle.contains("MacSnap Recording"), "#82: zoomed export does not show raw filename stem, got '\(zoomedTitle)'")
    check(
        rawTitle.replacing("Recording · ", with: "") == zoomedTitle.replacing("Zoomed · ", with: ""),
        "#82: recordings and zoomed exports share identical date/time formatting style"
    )

    let collisionTitle = LibraryCaptureTitleFormatter.recordingTitle(
        forFileName: "MacSnap Recording 2026-12-06 at 19.22.44 2.mp4",
        locale: locale,
        calendar: calendar
    )
    check(collisionTitle == "\(rawTitle) (2)", "#82: collision suffix formatted cleanly, got '\(collisionTitle ?? "nil")'")

    let zoomedCollisionTitle = LibraryCaptureTitleFormatter.recordingTitle(
        forFileName: "MacSnap Recording 2026-12-06 at 19.22.44 (zoomed) 2.mp4",
        locale: locale,
        calendar: calendar
    )
    check(zoomedCollisionTitle == "\(zoomedTitle) (2)", "#82: zoomed collision suffix formatted cleanly, got '\(zoomedCollisionTitle ?? "nil")'")

    let customRecording = CaptureItem(
        url: URL(filePath: "/tmp/Site Manager Walkthrough.mp4"),
        fileName: "Site Manager Walkthrough.mp4",
        modificationDate: recordingEndDate,
        isVideo: true,
        ocrText: "",
        hasOCRSidecar: false
    )
    check(customRecording.displayTitle(locale: locale, calendar: calendar) == "Site Manager Walkthrough", "#82: custom recording title preserved")

    let customZoomed = CaptureItem(
        url: URL(filePath: "/tmp/Site Manager Walkthrough (zoomed).mp4"),
        fileName: "Site Manager Walkthrough (zoomed).mp4",
        modificationDate: exportMtime,
        isVideo: true,
        ocrText: "",
        hasOCRSidecar: false
    )
    check(customZoomed.displayTitle(locale: locale, calendar: calendar) == "Site Manager Walkthrough (zoomed)", "#82: custom zoomed export title preserved")

    check(
        ParsedRecordingFileName.parse(fileName: "MacSnap Recording 2026-02-31 at 19.22.44.mp4", calendar: calendar) == nil,
        "#82: invalid calendar date returns nil"
    )
    check(screenshotItem.displayTitle(locale: locale, calendar: calendar) == "Level 2 east side checklist", "#82: screenshot OCR title unchanged")

    // One canonical date per item across title, List Date column, day grouping, sorting, and Today/Week filters.
    let localParsed = ParsedRecordingFileName.parse(fileName: recordingURL.lastPathComponent)
    check(recordingItem.displayDate == localParsed?.startDate, "#82: raw recording displayDate derives from filename start time")
    check(zoomedExportItem.displayDate == localParsed?.startDate, "#82: zoomed export displayDate matches filename start time consistently")

    let localCal = Calendar.current
    let dec6Noon = try makeDate(year: 2026, month: 12, day: 6, hour: 12, minute: 0, second: 0, in: localCal)
    let midnightCrossingItem = CaptureItem(
        url: URL(filePath: "/tmp/MacSnap Recording 2026-12-05 at 23.59.45.mp4"),
        fileName: "MacSnap Recording 2026-12-05 at 23.59.45.mp4",
        modificationDate: try makeDate(year: 2026, month: 12, day: 6, hour: 0, minute: 0, second: 15, in: localCal),
        isVideo: true,
        duration: 30,
        hasEventLog: true,
        ocrText: "",
        hasOCRSidecar: false
    )
    let dec5Groups = CaptureDateGroup.group([midnightCrossingItem], now: dec6Noon, calendar: localCal)
    check(
        dec5Groups.count == 1 && dec5Groups[0].day == localCal.startOfDay(for: midnightCrossingItem.displayDate),
        "#82: day grouping uses displayDate (Dec 5 start time, not Dec 6 mtime)"
    )
    check(
        !LibraryFilter.today.matches(midnightCrossingItem, pinnedURLs: [], now: dec6Noon, calendar: localCal),
        "#82: Today filter uses displayDate (Dec 5 start time is not Today on Dec 6)"
    )
    check(
        LibraryFilter.thisWeek.matches(midnightCrossingItem, pinnedURLs: [], now: dec6Noon, calendar: localCal),
        "#82: This Week filter uses displayDate"
    )
    let sortedByDate = LibrarySortOrder.dateNewest.sort([midnightCrossingItem, recordingItem])
    check(sortedByDate.first?.id == recordingItem.id, "#82: date sort orders by displayDate")

    // Editor window title uses the same shared Library formatter.
    let editorAutoModel = RecordingEditorModel(masterVideoURL: recordingURL, persistsToDisk: false)
    check(
        editorAutoModel.recordingTitle == recordingItem.displayTitle,
        "#82: RecordingEditorModel.recordingTitle matches Library title ('\(editorAutoModel.recordingTitle)' vs '\(recordingItem.displayTitle)')"
    )
    editorAutoModel.tearDown()

    let editorCustomModel = RecordingEditorModel(
        masterVideoURL: URL(filePath: "/tmp/Site Manager Walkthrough.mp4"),
        persistsToDisk: false
    )
    check(
        editorCustomModel.recordingTitle == "Site Manager Walkthrough",
        "#82: RecordingEditorModel.recordingTitle preserves custom filename"
    )
    editorCustomModel.tearDown()

    // 3. Editor open decision & coordinator session protection
    let coordinator = RecordingEditorCoordinator(observeLibraryNotifications: false)

    // Initial open when editor is closed -> loadRecording
    let initialRequestID = coordinator.openRequestID
    let decision1 = coordinator.prepare(masterVideoURL: recordingURL)
    check(decision1 == .loadRecording, "#82: initial open loads recording")
    check(coordinator.activeMasterVideoURL == recordingURL, "#82: initial open sets active URL")
    check(coordinator.openRequestID != initialRequestID, "#82: initial open bumps openRequestID")

    // Simulate editor mounted and loaded
    coordinator.setEditorOpen(true)
    coordinator.setCanReuseActiveSession(true)
    let loadedRequestID = coordinator.openRequestID

    // Re-opening the same recording focuses existing without regenerating openRequestID
    let decision2 = coordinator.prepare(masterVideoURL: recordingURL)
    check(decision2 == .focusExisting, "#82: re-opening same URL focuses existing session")
    check(coordinator.openRequestID == loadedRequestID, "#82: re-opening same URL keeps openRequestID unchanged")
    check(coordinator.pendingSwitchMasterVideoURL == nil, "#82: no pending switch on same URL")

    // Unstandardized equivalent path also matches same recording
    let unstandardizedSameURL = URL(filePath: "/tmp/subdir/../MacSnap Recording 2026-12-06 at 19.22.44.mp4")
    let decision3 = coordinator.prepare(masterVideoURL: unstandardizedSameURL)
    check(decision3 == .focusExisting, "#82: unstandardized same path focuses existing session")
    check(coordinator.openRequestID == loadedRequestID, "#82: unstandardized same path keeps openRequestID unchanged")

    // Opening a different recording while idle loads immediately
    let decision4 = coordinator.prepare(masterVideoURL: secondRecordingURL)
    check(decision4 == .loadRecording, "#82: different URL while idle loads immediately")
    check(coordinator.activeMasterVideoURL == secondRecordingURL, "#82: active URL switches to second recording")
    check(coordinator.openRequestID != loadedRequestID, "#82: switching while idle bumps openRequestID")

    // Opening a different recording while exporting asks first
    coordinator.setExporting(true)
    let exportingRequestID = coordinator.openRequestID
    let decision5 = coordinator.prepare(masterVideoURL: recordingURL)
    check(decision5 == .confirmSwitchDuringExport, "#82: different URL while exporting requests confirmation")
    check(coordinator.activeMasterVideoURL == secondRecordingURL, "#82: active URL preserved while awaiting confirmation")
    check(coordinator.openRequestID == exportingRequestID, "#82: openRequestID unchanged while awaiting confirmation")
    check(coordinator.pendingSwitchMasterVideoURL == recordingURL, "#82: pending switch URL recorded")
    check(
        coordinator.pendingSwitchDisplayTitle?.hasPrefix("Recording · ") == true,
        "#82: pending switch display title uses readable recording title"
    )

    // Re-opening the currently exporting recording focuses existing and clears pending switch
    let decision6 = coordinator.prepare(masterVideoURL: secondRecordingURL)
    check(decision6 == .focusExisting, "#82: re-opening same URL while exporting focuses existing")
    check(coordinator.pendingSwitchMasterVideoURL == nil, "#82: re-opening same URL clears stale pending switch")
    check(coordinator.openRequestID == exportingRequestID, "#82: re-opening same URL while exporting keeps openRequestID")

    // Trigger confirmation again, then cancel -> export continues undisturbed
    _ = coordinator.prepare(masterVideoURL: recordingURL)
    coordinator.cancelPendingSwitch()
    check(coordinator.pendingSwitchMasterVideoURL == nil, "#82: cancelPendingSwitch clears pending URL")
    check(coordinator.activeMasterVideoURL == secondRecordingURL, "#82: cancelPendingSwitch keeps current recording")
    check(coordinator.openRequestID == exportingRequestID, "#82: cancelPendingSwitch keeps openRequestID")

    // Trigger confirmation again, then confirm -> switches to requested recording
    _ = coordinator.prepare(masterVideoURL: recordingURL)
    coordinator.confirmPendingSwitch()
    check(coordinator.pendingSwitchMasterVideoURL == nil, "#82: confirmPendingSwitch clears pending URL")
    check(coordinator.activeMasterVideoURL == recordingURL, "#82: confirmPendingSwitch switches active URL")
    check(coordinator.openRequestID != exportingRequestID, "#82: confirmPendingSwitch bumps openRequestID")
    check(!coordinator.isExporting, "#82: confirmPendingSwitch clears exporting flag for next recording")

    // Re-opening after load failure reloads instead of reusing broken session
    let afterConfirmID = coordinator.openRequestID
    coordinator.setCanReuseActiveSession(false)
    let decision7 = coordinator.prepare(masterVideoURL: recordingURL)
    check(decision7 == .loadRecording, "#82: failed session is reloaded rather than reused")
    check(coordinator.openRequestID != afterConfirmID, "#82: reloading failed session bumps openRequestID")

    // Closing the editor resets open/export state so re-opening the same URL loads fresh
    coordinator.setCanReuseActiveSession(true)
    coordinator.setExporting(true)
    coordinator.setEditorOpen(false)
    check(!coordinator.isEditorOpen && !coordinator.isExporting, "#82: closing editor clears open & exporting state")
    let closedID = coordinator.openRequestID
    let decision8 = coordinator.prepare(masterVideoURL: recordingURL)
    check(decision8 == .loadRecording && coordinator.openRequestID != closedID, "#82: opening after window close reloads")

    // 4. Optional offscreen light + dark screenshots for PR #82
    guard let screenshotDir else { return }
    let fm = FileManager.default
    try fm.createDirectory(at: screenshotDir, withIntermediateDirectories: true)

    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-issue82-shots-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    func makeSampleImage(size: CGSize, topColor: NSColor, bottomColor: NSColor, badge: String) throws -> CGImage {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width),
            pixelsHigh: Int(size.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw NSError(domain: "Issue82Test", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not allocate sample image"])
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let rect = CGRect(origin: .zero, size: size)
        if let gradient = NSGradient(starting: bottomColor, ending: topColor) {
            gradient.draw(in: rect, angle: 90)
        }
        let cardRect = rect.insetBy(dx: 36, dy: 28)
        NSColor.windowBackgroundColor.withAlphaComponent(0.92).setFill()
        NSBezierPath(roundedRect: cardRect, xRadius: 10, yRadius: 10).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 18, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
        ]
        (badge as NSString).draw(at: CGPoint(x: cardRect.minX + 18, y: cardRect.midY - 10), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
        guard let image = rep.cgImage else {
            throw NSError(domain: "Issue82Test", code: 3, userInfo: [NSLocalizedDescriptionKey: "Could not read sample CGImage"])
        }
        return image
    }

    let shotRawURL = tempDir.appending(path: "MacSnap Recording 2026-12-06 at 19.22.44.mp4")
    let shotZoomedURL = tempDir.appending(path: "MacSnap Recording 2026-12-06 at 19.22.44 (zoomed).mp4")
    let shotImageURL = tempDir.appending(path: "MacSnap 2026-12-06 at 19.30.00.png")

    try writePNG(
        try makeSampleImage(
            size: CGSize(width: 480, height: 300),
            topColor: NSColor(calibratedRed: 0.16, green: 0.36, blue: 0.62, alpha: 1),
            bottomColor: NSColor(calibratedRed: 0.08, green: 0.18, blue: 0.34, alpha: 1),
            badge: "Level 2 east side"
        ),
        to: shotImageURL
    )
    // Write small synthetic videos for realistic video thumbnails.
    try await generateSyntheticMP4(
        at: shotRawURL,
        width: 640,
        height: 400,
        fps: 15,
        frameCount: 15,
        renderWorkspacePattern: true
    )
    try await generateSyntheticMP4(
        at: shotZoomedURL,
        width: 640,
        height: 400,
        fps: 15,
        frameCount: 15,
        renderWorkspacePattern: true
    )

    let localCalendar = Calendar.current
    let shotItems = [
        CaptureItem(
            url: shotRawURL,
            fileName: shotRawURL.lastPathComponent,
            modificationDate: try makeDate(year: 2026, month: 12, day: 6, hour: 19, minute: 23, second: 16, in: localCalendar),
            fileSize: 4_820_000,
            pixelWidth: 1920,
            pixelHeight: 1080,
            isVideo: true,
            duration: 32,
            hasEventLog: true,
            ocrText: "",
            hasOCRSidecar: false
        ),
        CaptureItem(
            url: shotZoomedURL,
            fileName: shotZoomedURL.lastPathComponent,
            modificationDate: try makeDate(year: 2026, month: 12, day: 6, hour: 19, minute: 45, second: 10, in: localCalendar),
            fileSize: 5_140_000,
            pixelWidth: 1920,
            pixelHeight: 1080,
            isVideo: true,
            duration: 28,
            hasEventLog: false,
            ocrText: "",
            hasOCRSidecar: false
        ),
        CaptureItem(
            url: shotImageURL,
            fileName: shotImageURL.lastPathComponent,
            modificationDate: try makeDate(year: 2026, month: 12, day: 6, hour: 19, minute: 30, second: 0, in: localCalendar),
            fileSize: 412_000,
            pixelWidth: 1440,
            pixelHeight: 900,
            isVideo: false,
            ocrText: "Level 2 east side",
            hasOCRSidecar: true
        ),
    ]

    let cache = ThumbnailCache()
    for item in shotItems {
        _ = await cache.image(for: item)
    }

    let appearances: [(suffix: String, appearance: NSAppearance.Name)] = [
        ("light", .aqua),
        ("dark", .darkAqua),
    ]

    for entry in appearances {
        let gridView = VStack(alignment: .leading, spacing: 12) {
            LibraryDateSectionHeader(title: "Today", count: shotItems.count)
            HStack(alignment: .top, spacing: LibraryLayout.gridSpacing) {
                ForEach(shotItems) { item in
                    LibraryGridItem(
                        item: item,
                        isSelected: item.id == shotRawURL,
                        isPinned: false,
                        isRenaming: false,
                        renameDraft: .constant(""),
                        showsFileSize: false,
                        actionTargets: [item],
                        customTagNames: [],
                        thumbnailCache: cache,
                        onSelect: { _ in },
                        onOpen: { _ in },
                        onOpenInDefaultApp: { _ in },
                        onEditRecording: { _ in },
                        onCopy: { _ in },
                        onPin: { _ in },
                        onRename: { _ in },
                        onCommitRename: {},
                        onCancelRename: {},
                        onToggleTag: { _, _ in },
                        onAddCustomTag: { _ in },
                        onReveal: { _ in },
                        onTrash: { _ in }
                    )
                    .frame(width: 240)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))

        try renderOffscreenView(
            gridView,
            size: CGSize(width: 800, height: 280),
            appearance: entry.appearance,
            to: screenshotDir.appending(path: "grid-titles-\(entry.suffix).png")
        )

        // SwiftUI `List` wraps `NSTableView`, which defers row layout offscreen without a window;
        // render the LibraryListView column header paired directly with `LibraryListRow` rows.
        let listView = VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Preview")
                    .frame(width: 48, alignment: .leading)
                Text("Title")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("Kind")
                    .frame(width: 100, alignment: .leading)
                Text("Date")
                    .frame(width: 128, alignment: .leading)
                Text("Size")
                    .frame(width: 92, alignment: .trailing)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)

            Divider()

            VStack(spacing: 0) {
                ForEach(Array(shotItems.enumerated()), id: \.element.id) { index, item in
                    LibraryListRow(
                        item: item,
                        isSelected: false,
                        isPinned: false,
                        isRenaming: false,
                        renameDraft: .constant(""),
                        showsFileSize: false,
                        thumbnailCache: cache,
                        onCommitRename: {},
                        onCancelRename: {}
                    )
                    .padding(.horizontal, 20)
                    .padding(.vertical, 4)
                    .background(index.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.035))
                }
            }
            Spacer(minLength: 0)
        }
        .background(Color(nsColor: .windowBackgroundColor))

        try renderOffscreenView(
            listView,
            size: CGSize(width: 800, height: 196),
            appearance: entry.appearance,
            to: screenshotDir.appending(path: "list-titles-\(entry.suffix).png")
        )

        let emptySearchView = LibraryEmptyView(
            hasAnyCaptures: true,
            hasScreenPermission: true,
            isSearching: true,
            searchText: "Site visit",
            selectedFilter: .all,
            onCaptureArea: {},
            onOpenScreenPermission: {},
            onClearSearch: {}
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))

        try renderOffscreenView(
            emptySearchView,
            size: CGSize(width: 640, height: 340),
            appearance: entry.appearance,
            to: screenshotDir.appending(path: "search-empty-\(entry.suffix).png")
        )
    }

    print("  Saved #82 Library screenshots to \(screenshotDir.path(percentEncoded: false))")
}

private func testEditorLayoutAndPolishIssue78(screenshotDir: URL?) throws {
    print("Running testEditorLayoutAndPolishIssue78...")

    // 1. Pure integer timecode formatting (tenths + frame precision).
    do {
        check(RecordingTransportBarView.formatTimecode(0.0) == "00:00.0", "#78: 0s tenths timecode")
        check(RecordingTransportBarView.formatTimecode(6.4) == "00:06.4", "#78: 6.4s tenths timecode")
        check(RecordingTransportBarView.formatTimecode(59.96) == "01:00.0", "#78: rounding carry into next minute")
        check(RecordingTransportBarView.formatTimecode(6000.0) == "100:00.0", "#78: >=100 minutes tenths timecode")
        check(RecordingTransportBarView.formatTimecode(-3.0) == "00:00.0", "#78: negative tenths clamps to zero")
        check(RecordingTransportBarView.formatTimecode(.nan) == "00:00.0", "#78: NaN tenths clamps to zero")
        check(RecordingTransportBarView.formatTimecode(.infinity) == "00:00.0", "#78: infinity tenths clamps to zero")

        check(RecordingTransportBarView.formatFrameTimecode(0.0, frameRate: 60.0) == "00:00 f00", "#78: 0s 60fps frame timecode")
        check(RecordingTransportBarView.formatFrameTimecode(5.0, frameRate: 60.0) == "00:05 f00", "#78: 5s 60fps frame timecode")
        check(
            RecordingTransportBarView.formatFrameTimecode(5.0 + 1.0 / 60.0, frameRate: 60.0) == "00:05 f01",
            "#78: +1 frame at 60fps visibly increments frame readout"
        )
        check(
            RecordingTransportBarView.formatFrameTimecode(5.0 + 59.0 / 60.0, frameRate: 60.0) == "00:05 f59",
            "#78: frame 59 at 60fps"
        )
        check(RecordingTransportBarView.formatFrameTimecode(6.0, frameRate: 60.0) == "00:06 f00", "#78: frame wraps at 60fps")
        check(
            RecordingTransportBarView.formatFrameTimecode(1.0 + 29.0 / 30.0, frameRate: 30.0) == "00:01 f29",
            "#78: frame 29 at 30fps"
        )
        check(RecordingTransportBarView.formatFrameTimecode(60.0, frameRate: 29.97) == "01:00 f00", "#78: 29.97fps frame readout at 60s")
        check(RecordingTransportBarView.formatFrameTimecode(600.0, frameRate: 29.97) == "10:00 f00", "#78: 29.97fps frame readout keeps real seconds (no drift)")
        check(RecordingTransportBarView.formatFrameTimecode(-1.0, frameRate: 60.0) == "00:00 f00", "#78: negative frame clamps to zero")
        check(RecordingTransportBarView.formatFrameTimecode(.nan, frameRate: 60.0) == "00:00 f00", "#78: NaN frame clamps to zero")

        // Every single frame step changes the paused frame timecode cleanly without duplicate or out-of-range frames.
        let masterURL = FileManager.default.temporaryDirectory.appending(path: "macsnap-issue78-step-\(UUID().uuidString).mp4")
        let model = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: false)
        defer { model.tearDown() }
        model.configureForTesting(duration: 10.0)
        model.seek(to: 2.0)
        var previous = RecordingTransportBarView.formatFrameTimecode(model.currentTime, frameRate: model.frameRate)
        check(previous == "00:02 f00", "#78: initial frame timecode at 2.0s")
        for stepIndex in 1...62 {
            model.step(byFrames: 1)
            let next = RecordingTransportBarView.formatFrameTimecode(model.currentTime, frameRate: model.frameRate)
            check(next != previous, "#78: frame step \(stepIndex) changes readout (\(previous) -> \(next))")
            check(!next.hasSuffix(":60"), "#78: frame index never reaches 60 (\(next))")
            previous = next
        }
        check(previous == "00:03 f02", "#78: 62 frame steps from 00:02:00 reach 00:03:02 (got \(previous))")
        model.step(byFrames: -1)
        check(
            RecordingTransportBarView.formatFrameTimecode(model.currentTime, frameRate: model.frameRate) == "00:03 f01",
            "#78: backward frame step decrements readout to 00:03:01"
        )
    }

    // 2. Narrow zoom segment label layout never truncates into "1,…".
    do {
        check(RecordingZoomTrackGeometry.segmentLabelLayout(forBlockWidth: 0) == .none, "#78: 0pt width hides label")
        check(RecordingZoomTrackGeometry.segmentLabelLayout(forBlockWidth: 17.9) == .none, "#78: sub-minimum width hides label")
        check(RecordingZoomTrackGeometry.segmentLabelLayout(forBlockWidth: 18.0) == .iconOnly, "#78: minimum block shows icon only")
        check(RecordingZoomTrackGeometry.segmentLabelLayout(forBlockWidth: 36.0) == .iconOnly, "#78: 36pt narrow block shows icon only")
        check(RecordingZoomTrackGeometry.segmentLabelLayout(forBlockWidth: 47.9) == .iconOnly, "#78: 47.9pt block shows icon only")
        check(RecordingZoomTrackGeometry.segmentLabelLayout(forBlockWidth: 48.0) == .zoomOnly, "#78: 48pt block shows compact zoom level")
        check(RecordingZoomTrackGeometry.segmentLabelLayout(forBlockWidth: 67.9) == .zoomOnly, "#78: 67.9pt block shows compact zoom level")
        check(RecordingZoomTrackGeometry.segmentLabelLayout(forBlockWidth: 68.0) == .iconAndZoom, "#78: 68pt+ block shows icon and zoom level")
        check(RecordingZoomTrackGeometry.segmentLabelLayout(forBlockWidth: .nan) == .none, "#78: NaN width hides label")
    }

    // 3. Player layer view uses transparent letterbox background instead of opaque black.
    do {
        let playerView = RecordingPlayerRepresentable.PlayerLayerView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        check(playerView.wantsLayer, "#78: PlayerLayerView is layer-backed")
        check(playerView.playerLayer.videoGravity == .resizeAspect, "#78: PlayerLayerView preserves aspect ratio")
        let bgAlpha = playerView.playerLayer.backgroundColor?.alpha ?? 1.0
        checkApprox(Double(bgAlpha), 0.0, "#78: PlayerLayerView letterbox background is transparent")
    }

    // 4. Auto-Detect naming & symbol consistency and Key Overlay undo naming.
    do {
        check(RecordingEditorModel.autoDetectTitle == "Auto-Detect", "#78: Auto-Detect title is consistent")
        check(RecordingEditorModel.autoDetectSymbolName != "sparkles", "#78: Auto-Detect replaces generic sparkles symbol")
        check(
            NSImage(systemSymbolName: RecordingEditorModel.autoDetectSymbolName, accessibilityDescription: nil) != nil,
            "#78: Auto-Detect SF Symbol exists on macOS (\(RecordingEditorModel.autoDetectSymbolName))"
        )
        check(
            RecordingEditorModel.autoDetectHelpText.localizedStandardContains(RecordingEditorModel.autoDetectTitle),
            "#78: Auto-Detect help text uses consistent Auto-Detect naming"
        )
        check(
            RecordingEditorModel.autoDetectUndoActionName.localizedStandardContains(RecordingEditorModel.autoDetectTitle),
            "#78: Auto-Detect undo name uses consistent Auto-Detect naming"
        )
        check(RecordingFrameBackgroundPreset.allCases.count == 7, "#78: 7 background presets match fixed 7-column row")

        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let masterURL = FileManager.default.temporaryDirectory.appending(path: "macsnap-issue78-undo-\(UUID().uuidString).mp4")
        let model = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: false)
        defer { model.tearDown(undoManager: undoManager) }
        model.configureForTesting(duration: 10.0)
        model.setShowKeyboardShortcuts(false, undoManager: undoManager)
        check(undoManager.undoActionName == "Hide Key Overlay", "#78: Key Overlay undo action name matches renamed section")
    }

    // 5. Offscreen layout screenshots at minimum size (inspector open + closed) and default size, light + dark.
    guard let screenshotDir else { return }
    try FileManager.default.createDirectory(at: screenshotDir, withIntermediateDirectories: true)

    let fixturesDir = recordingFixturesDirectory()
    let logData = try Data(contentsOf: fixturesDir.appending(path: "topbar-hover-nav-26s.events.json"))
    let log = try RecordingEventLog.decodeJSON(logData)
    let duration = log.video.duration
    let sourceSize = CGSize(width: log.video.width, height: log.video.height)
    let previewURL = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../docs/screenshots/recording-f8b/01-idle-full-frame.png")
    guard let source = CGImageSourceCreateWithURL(previewURL as CFURL, nil),
          let previewImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        check(false, "#78: preview image for layout screenshots")
        return
    }
    let thumbs = Array(repeating: previewImage, count: 10)
    let waveform: [Float] = (0..<160).map { (index: Int) -> Float in
        let t = Double(index)
        let envelope: Double = 0.6 + 0.4 * abs(cos(t * 0.047))
        return Float(0.25 + 0.55 * abs(sin(t * 0.21)) * envelope)
    }
    let masterURL = FileManager.default.temporaryDirectory.appending(path: "Quarterly report.mp4")

    // Narrow (~24pt), medium (~56pt), and wide (~110pt) segments to verify no "1,…" truncation.
    let testSegments = [
        ZoomSegment(startTime: 1.5, endTime: 2.3, zoomLevel: 1.8, focus: .center, source: .click),
        ZoomSegment(startTime: 5.0, endTime: 7.4, zoomLevel: 2.0, focus: .center, source: .typing),
        ZoomSegment(startTime: 11.0, endTime: 16.2, zoomLevel: 1.9, focus: .center, source: .manual),
        ZoomSegment(startTime: 20.0, endTime: 21.8, zoomLevel: 2.2, focus: .center, source: .dwell),
    ]

    func makeLayoutModel(trimmed: Bool, withShortcuts: Bool, selectSecond: Bool) -> RecordingEditorModel {
        let model = RecordingEditorModel(masterVideoURL: masterURL, defaultConfig: .default, persistsToDisk: false)
        let eventLogWithShortcuts = withShortcuts
            ? RecordingEventLog(
                schemaVersion: log.schemaVersion,
                createdAt: log.createdAt,
                videoFileName: log.videoFileName,
                source: log.source,
                video: log.video,
                audio: log.audio,
                keyTimingEnabled: log.keyTimingEnabled,
                cursorSamples: log.cursorSamples,
                events: log.events,
                geometryUpdates: log.geometryUpdates,
                shortcutEvents: [
                    RecordingEventLog.ShortcutEvent(t: 3.0, display: "⌘C"),
                    RecordingEventLog.ShortcutEvent(t: 8.5, display: "⌘V"),
                ]
            )
            : log
        var project = RecordingEditProject.initial(duration: duration, eventLog: eventLogWithShortcuts)
        project.segments = testSegments
        project.frameStyle.isEnabled = true
        if trimmed {
            project.trimRange = RecordingTrimRange(startTime: 1.4, endTime: duration - 2.2)
        }
        model.configureForTesting(
            duration: duration,
            sourceSize: sourceSize,
            eventLog: eventLogWithShortcuts,
            project: project,
            thumbnails: thumbs,
            waveformSamples: waveform
        )
        model.seek(to: 6.0 + 14.0 / 60.0)
        if selectSecond {
            model.selectSegment(testSegments[1].id)
        }
        return model
    }

    let minSize = CGSize(width: RecordingEditorWindow.minWindowWidth, height: RecordingEditorWindow.minWindowHeight)
    let defaultSize = CGSize(width: RecordingEditorWindow.defaultWindowWidth, height: RecordingEditorWindow.defaultWindowHeight)

    let minOpenModel = makeLayoutModel(trimmed: false, withShortcuts: false, selectSecond: false)
    let minClosedModel = makeLayoutModel(trimmed: true, withShortcuts: false, selectSecond: true)
    let defaultOpenModel = makeLayoutModel(trimmed: true, withShortcuts: true, selectSecond: false)
    defer {
        minOpenModel.tearDown()
        minClosedModel.tearDown()
        defaultOpenModel.tearDown()
    }

    let specs: [(name: String, model: RecordingEditorModel, size: CGSize, inspector: Bool)] = [
        ("01-min-inspector-open", minOpenModel, minSize, true),
        ("02-min-inspector-closed", minClosedModel, minSize, false),
        ("03-default-inspector-open", defaultOpenModel, defaultSize, true),
    ]

    for spec in specs {
        let view = RecordingEditorWorkspaceView(
            model: spec.model,
            previewSnapshotImage: previewImage,
            isInspectorVisible: spec.inspector
        )
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            try renderOffscreenView(
                view,
                size: spec.size,
                appearance: appearance,
                to: screenshotDir.appending(path: "\(spec.name)-\(suffix).png")
            )
        }
    }

    // Also render tall inspector strips (untrimmed without shortcuts, trimmed with shortcuts) so all
    // sections including Key Overlay, 7-column Frame swatches, and conditional Trim are visible in full.
    let inspectorSpecs: [(name: String, model: RecordingEditorModel)] = [
        ("04-inspector-untrimmed-no-keys", minOpenModel),
        ("05-inspector-trimmed-with-keys", defaultOpenModel),
    ]
    for spec in inspectorSpecs {
        let view = RecordingEditorInspectorView(model: spec.model)
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            try renderOffscreenView(
                view,
                size: CGSize(width: RecordingEditorInspectorView.width, height: 1120),
                appearance: appearance,
                to: screenshotDir.appending(path: "\(spec.name)-\(suffix).png")
            )
        }
    }

    print("  Saved #78 editor layout screenshots to \(screenshotDir.path(percentEncoded: false))")
}

// MARK: - Issue #117: visible way back to recording settings

private func testInspectorBackIssue117(screenshotDir: URL?) throws {
    print("Running testInspectorBackIssue117...")

    func makeModel() -> RecordingEditorModel {
        let model = RecordingEditorModel(
            masterVideoURL: URL(filePath: "/tmp/macsnap-preview.mp4"),
            persistsToDisk: false
        )
        model.configureForTesting(
            duration: 12.0,
            project: RecordingEditProject(
                segments: [
                    ZoomSegment(startTime: 1.0, endTime: 4.5, zoomLevel: 1.8, focus: .center, source: .click),
                    ZoomSegment(startTime: 6.5, endTime: 10.0, zoomLevel: 2.0, focus: .center, source: .manual),
                ],
                trimRange: .full(duration: 12.0)
            )
        )
        return model
    }

    // Video occupies the middle of a 400x300 stage; the rest is letterbox / frame padding.
    let contentRect = CGRect(x: 50, y: 30, width: 300, height: 240)
    let letterbox = CGPoint(x: 10, y: 150)
    let insideVideo = CGPoint(x: 125, y: 90)

    let model = makeModel()
    defer { model.tearDown() }
    let firstID = model.project.segments[0].id

    model.selectSegment(firstID)
    RecordingPreviewFocusOverlayView.applyTap(at: letterbox, contentRect: contentRect, model: model, undoManager: nil)
    check(model.selectedSegmentID == nil && !model.isTrimSelected, "#117: letterbox click deselects a segment")

    model.selectTrim()
    RecordingPreviewFocusOverlayView.applyTap(at: letterbox, contentRect: contentRect, model: model, undoManager: nil)
    check(!model.isTrimSelected, "#117: letterbox click deselects trim even though focus can't be set")

    model.selectSegment(firstID)
    RecordingPreviewFocusOverlayView.applyTap(at: insideVideo, contentRect: contentRect, model: model, undoManager: nil)
    check(model.selectedSegmentID == firstID, "#117: click inside the video keeps the segment selected")
    check(model.project.segments[0].focus != .center, "#117: click inside the video still moves the focus point")

    model.clearSelection()
    RecordingPreviewFocusOverlayView.applyTap(at: letterbox, contentRect: contentRect, model: model, undoManager: nil)
    check(model.selectedSegmentID == nil && !model.isTrimSelected, "#117: letterbox click with nothing selected is a no-op")

    guard let screenshotDir else { return }
    try FileManager.default.createDirectory(at: screenshotDir, withIntermediateDirectories: true)
    let states: [(name: String, select: (RecordingEditorModel) -> Void)] = [
        ("01-nothing-selected", { _ in }),
        ("02-segment-selected", { $0.selectSegment($0.project.segments[1].id) }),
        ("03-trim-selected", { $0.selectTrim() }),
    ]
    for state in states {
        let shotModel = makeModel()
        defer { shotModel.tearDown() }
        state.select(shotModel)
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            try renderOffscreenView(
                RecordingEditorInspectorView(model: shotModel),
                size: CGSize(width: RecordingEditorInspectorView.width, height: 560),
                appearance: appearance,
                to: screenshotDir.appending(path: "\(state.name)-\(suffix).png")
            )
        }
    }
    print("  Saved #117 inspector back screenshots to \(screenshotDir.path(percentEncoded: false))")
}

// MARK: - Issue #105: timeline zoom + separable trim handles

/// Which tenth of the frame width holds the bright moving band drawn by `renderMovingBand` clips.
private func brightBandDecile(_ image: CGImage) -> Int {
    let width = 100
    let height = 10
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(
            data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    guard drawn else { return -1 }
    // Band is yellow (high G, low B); the background is purple (low G, high B).
    var best = (decile: -1, score: Int.min)
    for decile in 0..<10 {
        var score = 0
        for x in (decile * 10 + 2)..<(decile * 10 + 8) {
            for y in 0..<height {
                let offset = (y * width + x) * 4
                score += Int(pixels[offset + 1]) - Int(pixels[offset + 2])
            }
        }
        if score > best.score { best = (decile, score) }
    }
    return best.decile
}

private func testTimelineZoomAndTrimHandlesIssue105(screenshotDir: URL?) async throws {
    print("Running testTimelineZoomAndTrimHandlesIssue105...")
    typealias Geo = RecordingTimelineZoomGeometry

    // 1. Repro: the pre-#105 layout put both handles inside the range (start at startX, end at endX − 12),
    //    so any range narrower than two handles overlapped and the end handle covered the start handle.
    do {
        let trackWidth = 780.0
        let duration = 600.0
        let startX = Geo.x(forTime: 240.0, totalDuration: duration, contentWidth: trackWidth)
        let endX = Geo.x(forTime: 240.0 + RecordingTrimRange.minDurationSeconds, totalDuration: duration, contentWidth: trackWidth)
        let legacyStartMinX = min(max(0, startX), max(0, trackWidth - 24))
        let legacyEndMinX = min(max(12, endX - 12), max(12, trackWidth - 12))
        check(legacyStartMinX + 12 > legacyEndMinX, "#105 repro: legacy handles overlap on a 0.25 s trim of a 10 min clip")

        let layout = Geo.trimHandleLayout(startX: startX, endX: endX, trackWidth: trackWidth)
        check(layout.startMaxX <= layout.endMinX + 1e-9, "#105: handles no longer overlap on a tiny trim (\(layout))")
        check(layout.startMaxX <= startX + 1e-9 && layout.endMinX >= endX - 1e-9, "#105: handles sit outside the trimmed range")
    }

    // 2. Sweep: handles never overlap, stay inside the track, keep full width when the track allows.
    do {
        var violations = 0
        for trackWidth in [24.0, 30.0, 100.0, 400.0, 780.0, 2400.0] {
            let steps = 40
            for i in 0...steps {
                for j in i...steps {
                    let startX = Double(i) / Double(steps) * trackWidth
                    let endX = Double(j) / Double(steps) * trackWidth
                    let layout = Geo.trimHandleLayout(startX: startX, endX: endX, trackWidth: trackWidth)
                    if layout.startMinX < -1e-9 || layout.endMaxX > trackWidth + 1e-9
                        || layout.startMaxX > layout.endMinX + 1e-9 || layout.width != Geo.trimHandleWidth {
                        violations += 1
                    }
                }
            }
        }
        check(violations == 0, "#105: trim handle layout sweep has no overlap/out-of-track cases (got \(violations))")
        let full = Geo.trimHandleLayout(startX: 0, endX: 780, trackWidth: 780)
        check(full.startMinX == 0 && full.endMinX == 768, "#105: untrimmed clip keeps handles at the track edges")
        let tiny = Geo.trimHandleLayout(startX: 10, endX: 12, trackWidth: 20)
        check(tiny.startMaxX <= tiny.endMinX && tiny.endMaxX <= 20, "#105: track narrower than two handles splits the width")
    }

    // 3. Short 1.5 s clip through the model: min trim holds, both handles separate and grabbable at Fit and zoomed.
    do {
        let masterURL = FileManager.default.temporaryDirectory.appending(path: "Site walkthrough-\(UUID().uuidString).mp4")
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let model = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: false)
        defer { model.tearDown(undoManager: undoManager) }
        model.configureForTesting(duration: 1.5)
        model.beginInteractiveEdit()
        model.previewTrimStart(0.7)
        model.previewTrimEnd(0.71)
        model.commitInteractiveEdit(actionName: "Trim", undoManager: undoManager)
        checkApprox(model.trimRange.duration, RecordingTrimRange.minDurationSeconds, tolerance: 1e-6, "#105: minimum trim length still holds on a 1.5 s clip")
        check(model.maxTimelineZoom == 1.5, "#105: 1.5 s clip zooms to at most 1 s visible (max \(model.maxTimelineZoom))")
        for (viewport, zoom) in [(120.0, 1.0), (780.0, 1.0), (780.0, 1.5)] {
            let content = Geo.contentWidth(viewportWidth: viewport, zoom: zoom)
            let startX = Geo.x(forTime: model.trimRange.startTime, totalDuration: model.totalDuration, contentWidth: content)
            let endX = Geo.x(forTime: model.trimRange.endTime, totalDuration: model.totalDuration, contentWidth: content)
            let layout = Geo.trimHandleLayout(startX: startX, endX: endX, trackWidth: content)
            check(layout.startMaxX <= layout.endMinX + 1e-9, "#105: 1.5 s clip handles separate at viewport \(viewport) zoom \(zoom)")
            // Each handle's centre resolves to itself (the end handle no longer covers the start handle).
            let startCentre = layout.startMinX + layout.width * 0.5
            check(!(startCentre >= layout.endMinX && startCentre <= layout.endMaxX), "#105: start handle centre is not under the end handle")
        }
    }

    // 4. time → x → time round trips at several zoom levels; tracks share one content width so they align.
    do {
        var maxError = 0.0
        var monotonic = true
        for duration in [1.5, 30.0, 600.0, 3600.0] {
            let zooms = [1.0, 2.0, 8.0, 37.5, Geo.maxZoom(totalDuration: duration)]
            for zoom in zooms {
                let clampedZoom = Geo.clampedZoom(zoom, totalDuration: duration)
                let content = Geo.contentWidth(viewportWidth: 780, zoom: clampedZoom)
                var previousX = -1.0
                for k in 0...200 {
                    let t = duration * Double(k) / 200.0
                    let x = Geo.x(forTime: t, totalDuration: duration, contentWidth: content)
                    let back = Geo.time(forX: x, totalDuration: duration, contentWidth: content)
                    maxError = max(maxError, abs(back - t))
                    if x <= previousX { monotonic = false }
                    previousX = x
                }
                checkApprox(Geo.x(forTime: duration, totalDuration: duration, contentWidth: content), content, "#105: clip end maps to content end (d \(duration), zoom \(clampedZoom))")
                // One visible viewport spans duration / zoom seconds.
                let visible = Geo.time(forX: 780, totalDuration: duration, contentWidth: content)
                checkApprox(visible, duration / clampedZoom, tolerance: 1e-9, "#105: viewport shows duration/zoom seconds (d \(duration), zoom \(clampedZoom))")
            }
        }
        check(maxError < 1e-9, "#105: time→x→time round trip error < 1e-9 s at all zooms (got \(maxError))")
        check(monotonic, "#105: x is strictly increasing in time at all zooms")
        checkApprox(Geo.time(forX: -50, totalDuration: 10, contentWidth: 500), 0, "#105: x before content clamps to 0 s")
        checkApprox(Geo.time(forX: 900, totalDuration: 10, contentWidth: 500), 10, "#105: x past content clamps to the end")
    }

    // 5. Zoom limits and model actions (⌘+ / ⌘− / Fit).
    do {
        check(Geo.maxZoom(totalDuration: 600) == 600, "#105: 10 min clip zooms down to 1 s visible")
        check(Geo.maxZoom(totalDuration: 0.8) == 1, "#105: sub-second clip cannot zoom")
        check(Geo.clampedZoom(0.25, totalDuration: 600) == 1, "#105: zoom never below Fit")
        check(Geo.clampedZoom(.nan, totalDuration: 600) == 1, "#105: NaN zoom resets to Fit")
        let model = RecordingEditorModel(
            masterVideoURL: FileManager.default.temporaryDirectory.appending(path: "Quarterly report-\(UUID().uuidString).mp4"),
            persistsToDisk: false
        )
        defer { model.tearDown() }
        model.configureForTesting(duration: 600)
        check(model.timelineZoom == 1 && !model.canZoomTimelineOut && model.canZoomTimelineIn, "#105: new editor starts at Fit")
        model.zoomTimelineIn()
        model.zoomTimelineIn()
        check(model.timelineZoom == 4, "#105: two ⌘+ steps zoom to 4× (got \(model.timelineZoom))")
        model.zoomTimelineOut()
        check(model.timelineZoom == 2, "#105: ⌘− halves the zoom")
        for _ in 0..<20 { model.zoomTimelineIn() }
        check(model.timelineZoom == 600 && !model.canZoomTimelineIn, "#105: ⌘+ stops at max zoom")
        model.fitTimeline()
        check(model.timelineZoom == 1, "#105: Fit resets to the whole clip")
        model.setTimelineZoom(300)
        model.configureForTesting(duration: 30)
        check(model.timelineZoom == 30, "#105: shorter clip re-clamps zoom (got \(model.timelineZoom))")
    }

    // 6. Playhead follow pages once per viewport, anchoring keeps a time under the same x, ruler ticks adapt.
    do {
        check(Geo.followOffset(playheadX: 400, offset: 0, viewportWidth: 780, contentWidth: 6240) == nil, "#105: visible playhead does not scroll")
        check(Geo.followOffset(playheadX: 400, offset: 0, viewportWidth: 780, contentWidth: 780) == nil, "#105: Fit never scrolls")
        if let paged = Geo.followOffset(playheadX: 770, offset: 0, viewportWidth: 780, contentWidth: 6240) {
            checkApprox(paged, 770 - 78, "#105: playhead near the trailing edge pages it to 10% from the leading edge")
        } else {
            check(false, "#105: playhead near the trailing edge pages")
        }
        checkApprox(Geo.followOffset(playheadX: 6239, offset: 0, viewportWidth: 780, contentWidth: 6240) ?? -1, 6240 - 780, "#105: paging clamps to the content end")
        checkApprox(Geo.followOffset(playheadX: 100, offset: 3000, viewportWidth: 780, contentWidth: 6240) ?? -1, 22, "#105: playhead behind the viewport pages back")

        for (duration, zoom) in [(600.0, 1.0), (600.0, 16.0), (600.0, 600.0), (30.0, 4.0)] {
            let content = Geo.contentWidth(viewportWidth: 780, zoom: zoom)
            let anchorTime = duration * 0.37
            let offset = Geo.offset(keeping: anchorTime, atViewportX: 300, totalDuration: duration, contentWidth: content, viewportWidth: 780)
            if zoom > 1 {
                checkApprox(Geo.time(forX: offset + 300, totalDuration: duration, contentWidth: content), anchorTime, tolerance: 1e-9, "#105: zoom anchor keeps time under the same x (zoom \(zoom))")
            } else {
                check(offset == 0, "#105: Fit anchor offset is 0")
            }
            let interval = Geo.rulerTickInterval(totalDuration: duration, contentWidth: content)
            let spacing = interval / duration * content
            check(spacing >= Geo.minRulerTickSpacing - 1e-9, "#105: ruler ticks ≥ 95 pt apart (d \(duration), zoom \(zoom), \(interval) s)")
        }
        check(Geo.rulerTickInterval(totalDuration: 600, contentWidth: 780) == 120, "#105: 10 min at Fit labels every 2 min")
        check(Geo.rulerTickInterval(totalDuration: 600, contentWidth: 780 * 600) == 0.2, "#105: max zoom labels every 0.2 s")

        for content in [1.0, 511.0, 780.0, 6240.0, 468_000.0] {
            let tiles = Geo.tiles(contentWidth: content, maxTileWidth: 512)
            checkApprox(Double(tiles.count) * tiles.width, content, tolerance: 1e-6, "#105: tiles cover content width \(content) exactly")
            check(tiles.width <= 512 + 1e-9, "#105: tiles never exceed max width")
        }
        check(Geo.visibleTileRange(tileCount: 100, tileWidth: 500, windowMinX: 10_240, windowMaxX: 11_776) == 20..<24, "#105: only tiles under the visible window are built")
        check(Geo.visibleTileRange(tileCount: 3, tileWidth: 500, windowMinX: 0, windowMaxX: 0) == 0..<3, "#105: before scroll geometry the leading tiles draw")
        check(Geo.visibleTileRange(tileCount: 10, tileWidth: 500, windowMinX: 9_000, windowMaxX: 99_000) == 10..<10, "#105: window past content builds no tiles")
        let window = RecordingTimelineVisibleWindow()
        window.update(offset: 10_000, viewportWidth: 780)
        check(window.minX <= 10_000 - 390 && window.maxX >= 10_000 + 780 + 390, "#105: visible window covers the viewport plus overscan")
        let before = (window.minX, window.maxX)
        window.update(offset: 10_004, viewportWidth: 780)
        check(window.minX == before.0 && window.maxX == before.1, "#105: small scrolls inside a quantum keep the same window")
        check(RecordingTimelineAudioWaveformView.resampledAmplitude([0, 1], at: 0.5) == 0.5, "#105: waveform resample interpolates between buckets")
        checkApprox(RecordingTimelineAudioWaveformView.resampledAmplitude([0.2, 1], at: 0.0), Double(Float(0.2)), "#105: waveform resample clamps at clip start")
        check(RecordingTimelineAudioWaveformView.resampledAmplitude([0.2, 1], at: 1.0) == 1.0, "#105: waveform resample clamps at clip end")
    }

    // 6b. Fix round: playhead follow respects manual scrolls; Fit filmstrip never repeats; zoom readout.
    do {
        // 8× on a 60 s clip at a 780 pt viewport: content 6240 pt, 7.5 s visible.
        let content = 6240.0
        var follow = RecordingTimelinePlayheadFollow()
        func tick(_ t: Double, playing: Bool = true, offset: Double) -> Double? {
            follow.offset(forPlayheadTime: t, isPlaying: playing, totalDuration: 60, offset: offset, viewportWidth: 780, contentWidth: content)
        }
        _ = tick(10.0, offset: 1040)
        follow.userScrollBegan()
        follow.userScrollEnded()
        // User scrolled to the end (offset 5460); playback ticks at ~10 s must not yank the view back.
        var yanked = false
        for k in 1...60 where tick(10.0 + Double(k) / 30.0, offset: 5460) != nil { yanked = true }
        check(!yanked && follow.isSuspended, "#105 S1: playback ticks don't undo a manual scroll")
        // Playhead reaches the viewport (offset 5460 = 52.5 s) after the scroll ended: follow resumes.
        _ = tick(53.0, offset: 5460)
        check(!follow.isSuspended, "#105 S1: follow resumes once the playhead is back in view")

        // M1: a gradual scroll (40 pt per 30 Hz tick, the reviewer's harness) that starts with the playhead
        // visible and then pushes it off screen must never be yanked back, in either direction.
        for direction in [1.0, -1.0] {
            var gradual = RecordingTimelinePlayheadFollow()
            var offset = 2600.0 // playhead at 30 s = x 3120, visible
            var playhead = 30.0
            _ = gradual.offset(forPlayheadTime: playhead, isPlaying: true, totalDuration: 60, offset: offset, viewportWidth: 780, contentWidth: content)
            gradual.userScrollBegan()
            var yanks = 0
            for _ in 0..<30 {
                offset = min(max(0, offset + 40 * direction), content - 780)
                playhead += 1.0 / 30.0
                if gradual.offset(forPlayheadTime: playhead, isPlaying: true, totalDuration: 60, offset: offset, viewportWidth: 780, contentWidth: content) != nil {
                    yanks += 1
                }
            }
            check(yanks == 0 && gradual.isSuspended, "#105 M1: gradual scroll \(direction > 0 ? "forward" : "back") past the playhead is not undone (yanks \(yanks))")
            // Momentum ends with the playhead off screen: still no yank.
            gradual.userScrollEnded()
            playhead += 1.0 / 30.0
            check(gradual.offset(forPlayheadTime: playhead, isPlaying: true, totalDuration: 60, offset: offset, viewportWidth: 780, contentWidth: content) == nil,
                  "#105 M1: scroll ending off the playhead keeps the user's position (\(direction > 0 ? "forward" : "back"))")
        }
        // While still scrolling, the playhead being visible does not resume following.
        var scrolling = RecordingTimelinePlayheadFollow()
        scrolling.userScrollBegan()
        _ = scrolling.offset(forPlayheadTime: 30, isPlaying: true, totalDuration: 60, offset: 2600, viewportWidth: 780, contentWidth: content)
        check(scrolling.isSuspended, "#105 M1: a visible playhead mid-scroll doesn't resume follow")

        follow.userScrollBegan()
        check(tick(30.0, offset: 0) != nil && !follow.isSuspended, "#105 S1: a seek jump while playing resumes follow and pages")
        follow.userScrollBegan()
        check(tick(30.05, playing: false, offset: 5460) != nil, "#105 S1: a step while paused resumes follow")
        follow.userScrollBegan()
        follow.playbackDidStart()
        check(!follow.isSuspended, "#105 S1: starting playback resumes follow")

        for viewport in [560.0, 780.0, 1430.0, 2000.0] {
            let maxTile = Geo.filmstripMaxTileWidth(trackHeight: 48, viewportWidth: viewport, thumbnailCount: 14)
            let tiles = Geo.tiles(contentWidth: viewport, maxTileWidth: maxTile)
            check(tiles.count <= 14, "#105 N3: Fit at \(viewport) pt builds ≤ 14 tiles for 14 thumbnails (got \(tiles.count))")
            check(!Geo.needsDenseFilmstripFrames(tileCount: tiles.count, thumbnailCount: 14), "#105 N3: Fit needs no extra frames at \(viewport) pt")
            let indices = (0..<tiles.count).map { index in
                Int(Geo.filmstripFrameTime(tileIndex: index, tileCount: tiles.count, totalDuration: 600) / 600 * 14)
            }
            check(Set(indices).count == indices.count, "#105 N3: Fit tiles at \(viewport) pt never repeat a thumbnail")
        }
        let zoomedTiles = Geo.tiles(contentWidth: 1430 * 64, maxTileWidth: Geo.filmstripMaxTileWidth(trackHeight: 48, viewportWidth: 1430, thumbnailCount: 14))
        check(Geo.needsDenseFilmstripFrames(tileCount: zoomedTiles.count, thumbnailCount: 14), "#105 S2: 64× zoom needs per-tile frames")

        check(RecordingTimelineZoomControlsView.zoomLabel(1) == "1×", "#105: zoom readout 1×")
        check(RecordingTimelineZoomControlsView.zoomLabel(2.5) == "2.5×", "#105: zoom readout 2.5×")
        check(RecordingTimelineZoomControlsView.zoomLabel(64) == "64×", "#105: zoom readout 64×")
        check(RecordingTimelineZoomControlsView.zoomLabel(600) == "600×", "#105: zoom readout 600×")
        check(RecordingTimelineZoomControlsView.zoomLabel(.nan) == "1×", "#105: zoom readout NaN")
    }

    // 7. Zoomed playback on a real 60 s fixture: only the playhead re-renders per frame; the timeline pages a
    //    few times; zoom steps reuse the generated thumbnails and waveform.
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-issue105-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }
    #if MACSNAP_RENDER_METRICS
    do {
        let (masterURL, _, previewImage) = try await make60s1080pEditorFixture(in: tempDir)
        let model = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: false)
        defer { model.tearDown() }
        await model.load()
        for _ in 0..<200 where model.isLoadingMedia {
            try await Task.sleep(for: .milliseconds(25))
        }
        check(model.waveformStatus == .loaded && !model.thumbnails.isEmpty, "#105: fixture media loaded")
        let thumbnailsBefore = model.thumbnails
        let waveformBefore = model.waveformSamples

        let size = CGSize(width: 1200, height: 760)
        let hostingView = NSHostingView(rootView: RecordingEditorWorkspaceView(
            model: model,
            previewSnapshotImage: previewImage,
            isInspectorVisible: true
        ).frame(width: size.width, height: size.height))
        hostingView.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        defer { window.contentView = nil; window.close() }
        func pumpFrame() {
            hostingView.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date.now.addingTimeInterval(0.0005))
            hostingView.layoutSubtreeIfNeeded()
        }
        for _ in 0..<5 { pumpFrame() }

        model.seek(to: 1.5, exact: true)
        pumpFrame()
        for _ in 0..<3 {
            model.zoomTimelineIn()
            pumpFrame()
        }
        check(model.timelineZoom == 8, "#105: zoomed to 8× for playback")
        check(
            model.thumbnails.count == thumbnailsBefore.count && zip(model.thumbnails, thumbnailsBefore).allSatisfy { $0 === $1 },
            "#105: zoom steps reuse the generated thumbnails (no regeneration)"
        )
        check(model.waveformSamples == waveformBefore, "#105: zoom steps reuse the waveform envelope")
        check(!model.isLoadingMedia, "#105: zoom steps start no media generation")

        model.handlePeriodicTimeUpdate(seconds: 1.5, rate: 1.0)
        pumpFrame()
        RecordingEditorRenderMetrics.reset()
        for tick in 1...300 {
            model.handlePeriodicTimeUpdate(seconds: 1.5 + Double(tick) / 30.0, rate: 1.0)
            pumpFrame()
        }
        let pages = RecordingEditorRenderMetrics.timelineBody
        check(RecordingEditorRenderMetrics.timelinePlayheadBody <= 300 + pages, "#105: zoomed playback updates the playhead once per frame plus once per page turn (got \(RecordingEditorRenderMetrics.timelinePlayheadBody), pages \(pages))")
        check(pages >= 1 && pages <= 4, "#105: 10 s zoomed playback (7.5 s visible) pages the timeline a few times, not per frame (got \(pages))")
        check(RecordingEditorRenderMetrics.timelineRulerBody <= pages, "#105: ruler re-renders only on page turns (got \(RecordingEditorRenderMetrics.timelineRulerBody))")
        check(RecordingEditorRenderMetrics.timelineVideoStripBody <= pages, "#105: filmstrip re-renders only on page turns (got \(RecordingEditorRenderMetrics.timelineVideoStripBody))")
        check(RecordingEditorRenderMetrics.transportBarBody == 0, "#105: zoomed playback does not re-render the transport bar")
        check(RecordingEditorRenderMetrics.workspaceBody == 0, "#105: zoomed playback does not re-render the workspace")
    }
    #endif

    // 7b. S2: a zoomed viewport on a 10 min clip with changing content gets its own frame per visible tile.
    let changingURL = tempDir.appending(path: "Quarterly report walkthrough.mp4")
    try await generateSyntheticMP4(at: changingURL, width: 640, height: 360, fps: 1, frameCount: 600, includeAudioTone: true, renderMovingBand: true)
    do {
        let viewport = 1430.0
        let content = viewport * 64
        let maxTile = Geo.filmstripMaxTileWidth(trackHeight: 48, viewportWidth: viewport, thumbnailCount: 14)
        let tiles = Geo.tiles(contentWidth: content, maxTileWidth: maxTile)
        let offset = Geo.offset(keeping: 312, atViewportX: viewport / 2, totalDuration: 600, contentWidth: content, viewportWidth: viewport)
        let window = RecordingTimelineVisibleWindow()
        window.update(offset: offset, viewportWidth: viewport)
        let visible = Geo.visibleTileRange(tileCount: tiles.count, tileWidth: tiles.width, windowMinX: window.minX, windowMaxX: window.maxX)
        let times = visible.map { Geo.filmstripFrameTime(tileIndex: $0, tileCount: tiles.count, totalDuration: 600) }
        check(Set(times.map { Int(($0 * 1000).rounded()) }).count == times.count, "#105 S2: each visible tile asks for a distinct frame time")
        check(times.count >= 16 && times.count <= RecordingTimelineFrameCache.countLimit, "#105 S2: only visible tiles (+overscan) are requested (got \(times.count))")
        let frameCache = RecordingTimelineFrameCache()
        let request = RecordingTimelineFrameCache.Request(
            url: changingURL,
            times: times,
            tolerance: 600.0 / Double(tiles.count) * 0.5,
            maxPixelSize: CGSize(width: tiles.width * 2, height: 96)
        )
        // A fling: the visible window moves every few ms (20 superseded requests for tiles that scrolled out),
        // then settles. The debounce + serialized batches decode only the settled tiles.
        let flingTimes: [[Double]] = (0..<20).map { step in (0..<5).map { Double(step * 5 + $0) + 1.0 } }
        for flingRequest in flingTimes {
            frameCache.request(RecordingTimelineFrameCache.Request(url: changingURL, times: flingRequest, tolerance: 0.1, maxPixelSize: CGSize(width: 170, height: 96)))
            try await Task.sleep(for: .milliseconds(5))
        }
        frameCache.request(request)
        await frameCache.waitForPendingFrames()
        check(flingTimes.joined().allSatisfy { frameCache.image(at: $0) == nil }, "#105 N-d: superseded fling requests were cancelled before decoding")
        check(frameCache.decodeCount == times.count, "#105 S-a: a fling decodes only the settled visible tiles (\(frameCache.decodeCount) decodes for \(times.count) tiles)")
        let images = times.compactMap { frameCache.image(at: $0) }
        check(images.count == times.count, "#105 S2: every visible tile got a decoded frame (\(images.count)/\(times.count))")
        check(images.allSatisfy { $0.width <= Int(tiles.width * 2) + 1 }, "#105 S2: decoded frames are tile-sized")
        // The clip draws a bright band that steps three tenths across per frame: tiles must show the band at
        // different positions (different frames), not one frame with a different tint.
        let bandPositions = images.map(brightBandDecile)
        check(Set(bandPositions).count >= 8, "#105 S2: tiles show distinct frames, band at \(Set(bandPositions).count) positions (\(bandPositions))")
        for (time, position) in zip(times, bandPositions) {
            let frame = Int(time.rounded(.down))
            if position != (frame * 3) % 10, position != ((frame + 1) * 3) % 10 {
                check(false, "#105 S2: tile at \(time) s shows its own frame (band decile \(position), frame \(frame))")
                break
            }
        }
        frameCache.cancelAll()
        check(frameCache.image(at: times[0]) == nil, "#105 S2: closing the editor drops cached frames")
    }

    // 8. Offscreen screenshots (light + dark): short clip handles, long clip at Fit and zoomed in, min window.
    guard let screenshotDir else { return }
    try fm.createDirectory(at: screenshotDir, withIntermediateDirectories: true)

    let shortURL = tempDir.appending(path: "Site walkthrough.mp4")
    try await generateSyntheticMP4(at: shortURL, width: 1280, height: 720, fps: 30, frameCount: 45, includeAudioTone: true, renderWorkspacePattern: true)
    let longURL = tempDir.appending(path: "Quarterly report review.mp4")
    try await generateSyntheticMP4(at: longURL, width: 1280, height: 720, fps: 1, frameCount: 600, includeAudioTone: true, renderWorkspacePattern: true)

    func loadedModel(_ url: URL) async throws -> RecordingEditorModel {
        let model = RecordingEditorModel(masterVideoURL: url, persistsToDisk: false)
        await model.load()
        for _ in 0..<400 where model.isLoadingMedia {
            try await Task.sleep(for: .milliseconds(25))
        }
        return model
    }

    let previewURL = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../docs/screenshots/recording-f8b/01-idle-full-frame.png")
    let previewImage = CGImageSourceCreateWithURL(previewURL as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }

    let undoManager = UndoManager()
    undoManager.groupsByEvent = false
    let shortModel = try await loadedModel(shortURL)
    let longModel = try await loadedModel(longURL)
    let changingModel = try await loadedModel(changingURL)
    defer {
        changingModel.tearDown(undoManager: undoManager)
        shortModel.tearDown(undoManager: undoManager)
        longModel.tearDown(undoManager: undoManager)
    }
    shortModel.beginInteractiveEdit()
    shortModel.previewTrimStart(0.6)
    shortModel.previewTrimEnd(0.6)
    shortModel.commitInteractiveEdit(actionName: "Trim", undoManager: undoManager)
    shortModel.seek(to: 0.7, exact: true)
    shortModel.selectTrim()

    let minSize = CGSize(width: RecordingEditorWindow.minWindowWidth, height: RecordingEditorWindow.minWindowHeight)
    let defaultSize = CGSize(width: RecordingEditorWindow.defaultWindowWidth, height: RecordingEditorWindow.defaultWindowHeight)

    struct Shot {
        let name: String
        let model: RecordingEditorModel
        let size: CGSize
        let inspector: Bool
        let playhead: Double
        let zoom: Double
        let trim: (Double, Double)?
    }
    let shots = [
        Shot(name: "01-short-clip-handles-min-window", model: shortModel, size: minSize, inspector: true, playhead: 0.7, zoom: 1, trim: nil),
        Shot(name: "02-long-clip-fit", model: longModel, size: defaultSize, inspector: true, playhead: 312, zoom: 1, trim: (45, 540)),
        Shot(name: "03-long-clip-zoomed-in", model: longModel, size: defaultSize, inspector: true, playhead: 312, zoom: 64, trim: (45, 540)),
        Shot(name: "04-long-clip-zoomed-min-window", model: longModel, size: minSize, inspector: false, playhead: 312, zoom: 16, trim: (45, 540)),
        Shot(name: "05-long-clip-fit-tiny-trim", model: longModel, size: defaultSize, inspector: false, playhead: 240.1, zoom: 1, trim: (240, 240.25)),
        Shot(name: "06-changing-clip-zoomed-frames", model: changingModel, size: defaultSize, inspector: false, playhead: 312, zoom: 64, trim: nil),
    ]

    for shot in shots {
        if let trim = shot.trim {
            shot.model.beginInteractiveEdit()
            shot.model.previewTrimStart(0)
            shot.model.previewTrimEnd(trim.1)
            shot.model.previewTrimStart(trim.0)
            shot.model.commitInteractiveEdit(actionName: "Trim", undoManager: undoManager)
            shot.model.selectTrim()
        }
        for (suffix, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            shot.model.fitTimeline()
            shot.model.seek(to: shot.playhead, exact: true)
            let appearance = NSAppearance(named: appearanceName)
            let hostingView = NSHostingView(rootView: RecordingEditorWorkspaceView(
                model: shot.model,
                previewSnapshotImage: previewImage,
                isInspectorVisible: shot.inspector
            )
            .frame(width: shot.size.width, height: shot.size.height)
            .environment(\.colorScheme, appearanceName == .darkAqua ? .dark : .light))
            hostingView.frame = CGRect(origin: .zero, size: shot.size)
            hostingView.appearance = appearance
            let window = NSWindow(contentRect: hostingView.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = appearance
            window.contentView = hostingView
            func pump() {
                hostingView.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date.now.addingTimeInterval(0.05))
                hostingView.layoutSubtreeIfNeeded()
            }
            pump()
            // Zoom after first layout so the timeline anchors on the playhead like ⌘+ does.
            shot.model.setTimelineZoom(shot.zoom)
            pump()
            pump()
            // Zoomed shots: suspend (not just spin the run loop) so the lazily decoded per-tile filmstrip
            // frames can hop back to the main actor and land.
            for _ in 0..<(shot.zoom > 1 ? 30 : 0) {
                try await Task.sleep(for: .milliseconds(50))
                pump()
            }
            guard let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) else {
                throw NSError(domain: "OffscreenRender", code: 1)
            }
            appearance?.performAsCurrentDrawingAppearance {
                hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
            }
            guard let png = rep.representation(using: .png, properties: [:]) else {
                throw NSError(domain: "OffscreenRender", code: 2)
            }
            try png.write(to: screenshotDir.appending(path: "\(shot.name)-\(suffix).png"), options: .atomic)
            window.contentView = nil
            window.close()
        }
    }
    print("  Saved #105 timeline zoom screenshots to \(screenshotDir.path(percentEncoded: false))")
}

#if MACSNAP_RENDER_METRICS
@MainActor
enum RecordingEditorRenderMetrics {
    static var workspaceBody = 0
    static var previewStageBody = 0
    static var previewStatusBadgesBody = 0
    static var previewFocusReticleBody = 0
    static var transportBarBody = 0
    static var transportTimecodeBody = 0
    static var timelineBody = 0
    static var timelineRulerBody = 0
    static var timelineVideoStripBody = 0
    static var timelineAudioWaveformBody = 0
    static var timelineZoomTrackBody = 0
    static var timelinePlayheadBody = 0
    static var zoomSegmentBlockBody = 0
    static var inspectorBody = 0

    static var liveCompositionUpdateCount = 0
    static var liveCompositionTotalSeconds = 0.0
    static var liveCompositionMaxSeconds = 0.0

    static func reset() {
        workspaceBody = 0
        previewStageBody = 0
        previewStatusBadgesBody = 0
        previewFocusReticleBody = 0
        transportBarBody = 0
        transportTimecodeBody = 0
        timelineBody = 0
        timelineRulerBody = 0
        timelineVideoStripBody = 0
        timelineAudioWaveformBody = 0
        timelineZoomTrackBody = 0
        timelinePlayheadBody = 0
        zoomSegmentBlockBody = 0
        inspectorBody = 0
        liveCompositionUpdateCount = 0
        liveCompositionTotalSeconds = 0.0
        liveCompositionMaxSeconds = 0.0
    }

    static func recordLiveCompositionUpdate(seconds: Double) {
        liveCompositionUpdateCount += 1
        liveCompositionTotalSeconds += seconds
        if seconds > liveCompositionMaxSeconds {
            liveCompositionMaxSeconds = seconds
        }
    }

    static func summary(label: String, wallSeconds: Double) -> String {
        let avgMs = liveCompositionUpdateCount > 0
            ? (liveCompositionTotalSeconds / Double(liveCompositionUpdateCount)) * 1000.0
            : 0.0
        return """
        [\(label)] wall=\(String(format: "%.1f ms", wallSeconds * 1000.0))
          bodies: workspace=\(workspaceBody), stage=\(previewStageBody) (badges=\(previewStatusBadgesBody), reticle=\(previewFocusReticleBody)), transport=\(transportBarBody) (timecode=\(transportTimecodeBody)), inspector=\(inspectorBody)
          timeline: root=\(timelineBody), ruler=\(timelineRulerBody), videoStrip=\(timelineVideoStripBody), waveform=\(timelineAudioWaveformBody), zoomTrack=\(timelineZoomTrackBody), playhead=\(timelinePlayheadBody), segmentBlocks=\(zoomSegmentBlockBody)
          liveComposition: calls=\(liveCompositionUpdateCount), total=\(String(format: "%.1f ms", liveCompositionTotalSeconds * 1000.0)), avg=\(String(format: "%.2f ms", avgMs)), max=\(String(format: "%.2f ms", liveCompositionMaxSeconds * 1000.0))
        """
    }
}

private func make60s1080pEditorFixture(in tempDir: URL) async throws -> (masterURL: URL, log: RecordingEventLog, previewImage: CGImage) {
    let width = 1920
    let height = 1080
    let duration = 60.0
    let masterURL = tempDir.appending(path: "Fixture60s1080p.mp4")

    // 60 frames at 1 fps produces a real 60.0 s 1920x1080 H.264 MP4 + 48 kHz audio track in < 1 s.
    try await generateSyntheticMP4(
        at: masterURL,
        width: width,
        height: height,
        fps: 1,
        frameCount: 60,
        includeAudioTone: true,
        renderWorkspacePattern: true
    )

    // Realistic 60 Hz cursor samples (3,601 samples) and 8 clicks across 60 s.
    var samples: [RecordingEventLog.CursorSample] = []
    samples.reserveCapacity(3601)
    for i in 0...3600 {
        let t = Double(i) / 60.0
        let x = 960.0 + sin(t * 0.45) * 520.0
        let y = 540.0 + cos(t * 0.35) * 280.0
        samples.append(.init(t: t, x: x, y: y, inside: true))
    }
    var events: [RecordingEventLog.InputEvent] = []
    for clickIdx in 0..<8 {
        let t = 3.0 + Double(clickIdx) * 7.0
        let x = (clickIdx % 2 == 0) ? 420.0 : 1480.0
        let y = (clickIdx % 3 == 0) ? 300.0 : 780.0
        events.append(.mouseDown(t: t, x: x, y: y, button: .left, clickCount: 1, inside: true))
        events.append(.mouseUp(t: t + 0.08, x: x, y: y, button: .left, inside: true))
    }

    let log = makeTestLog(width: width, height: height, duration: duration, fps: 60, cursorSamples: samples, events: events)
    try RecordingEventLogWriter.write(log, to: RecordingFileNaming.eventsSidecarURL(for: masterURL))

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: 160,
        height: 90,
        bitsPerComponent: 8,
        bytesPerRow: 160 * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(red: 0.16, green: 0.22, blue: 0.34, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
    let previewImage = ctx.makeImage()!

    return (masterURL, log, previewImage)
}

private func runEditorPerformanceMeasurementIssue83() async throws {
    print("Running runEditorPerformanceMeasurementIssue83 (60s 1080p fixture)...")
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-issue83-perf-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let (masterURL, _, previewImage) = try await make60s1080pEditorFixture(in: tempDir)
    let undoManager = UndoManager()
    undoManager.groupsByEvent = false

    let model = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: false)
    defer { model.tearDown(undoManager: undoManager) }
    await model.load()
    check(model.isLoaded, "#83 perf: 60s 1080p fixture loaded")

    // Wait for media generation (thumbnails + waveform) to finish so the timeline renders full filmstrip + waveform.
    for _ in 0..<200 where model.isLoadingMedia {
        try await Task.sleep(for: .milliseconds(25))
    }

    // Apply a realistic trim and 6 well-spaced zoom segments so dragging has full freedom across 5 s.
    model.beginInteractiveEdit()
    model.previewTrimStart(1.0)
    model.previewTrimEnd(58.0)
    model.commitInteractiveEdit(actionName: "Trim", undoManager: undoManager)
    for seg in model.project.segments {
        model.deleteSegment(id: seg.id, undoManager: undoManager)
    }
    for start in [2.0, 14.0, 24.0, 34.0, 44.0, 52.0] {
        model.seek(to: start, exact: true)
        _ = model.addSegmentAtPlayhead(undoManager: undoManager)
    }
    check(model.project.segments.count == 6, "#83 perf: fixture has 6 zoom segments (got \(model.project.segments.count))")

    let app = NSApplication.shared
    _ = app
    let size = CGSize(width: 1200, height: 760)
    let rootView = RecordingEditorWorkspaceView(
        model: model,
        previewSnapshotImage: previewImage,
        isInspectorVisible: true
    )
    .frame(width: size.width, height: size.height)

    let hostingView = NSHostingView(rootView: rootView)
    hostingView.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(
        contentRect: CGRect(origin: .zero, size: size),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentView = hostingView
    defer { window.contentView = nil; window.close() }

    func pumpFrame() {
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date.now.addingTimeInterval(0.0005))
        hostingView.layoutSubtreeIfNeeded()
    }

    // Stabilize initial geometry (tracksWidth via onGeometryChange).
    for _ in 0..<5 {
        pumpFrame()
    }

    // 1. 10 s simulated playback at 30 Hz (300 ticks), no segment selected.
    model.clearSelection()
    model.handlePeriodicTimeUpdate(seconds: 1.5, rate: 1.0)
    pumpFrame()
    RecordingEditorRenderMetrics.reset()
    let playNoSelStart = ContinuousClock.now
    for tick in 1...300 {
        let t = 1.5 + Double(tick) / 30.0
        model.handlePeriodicTimeUpdate(seconds: t, rate: 1.0)
        pumpFrame()
    }
    let playNoSelElapsed = playNoSelStart.duration(to: .now)
    let playNoSelSec = Double(playNoSelElapsed.components.seconds) + Double(playNoSelElapsed.components.attoseconds) / 1e18
    print(RecordingEditorRenderMetrics.summary(label: "Playback 10s @ 30Hz (no selection)", wallSeconds: playNoSelSec))

    // 2. 10 s simulated playback at 30 Hz (300 ticks), WITH a zoom segment selected.
    if let firstSeg = model.project.segments.first {
        model.selectSegment(firstSeg.id)
    }
    model.handlePeriodicTimeUpdate(seconds: 1.5, rate: 1.0)
    pumpFrame()
    RecordingEditorRenderMetrics.reset()
    let playSelStart = ContinuousClock.now
    for tick in 1...300 {
        let t = 1.5 + Double(tick) / 30.0
        model.handlePeriodicTimeUpdate(seconds: t, rate: 1.0)
        pumpFrame()
    }
    let playSelElapsed = playSelStart.duration(to: .now)
    let playSelSec = Double(playSelElapsed.components.seconds) + Double(playSelElapsed.components.attoseconds) / 1e18
    print(RecordingEditorRenderMetrics.summary(label: "Playback 10s @ 30Hz (segment selected)", wallSeconds: playSelSec))

    // 3. 5 s segment drag at 120 Hz pointer rate (600 events over 5.0 s real time, 60 Hz display layout) + commit.
    model.pause()
    model.seek(to: 15.0, exact: true)
    guard model.project.segments.count >= 2 else {
        check(false, "#83 perf: fixture needs at least 2 zoom segments")
        return
    }
    let dragSeg = model.project.segments[1]
    let dragStart = dragSeg.startTime
    model.selectSegment(dragSeg.id)
    pumpFrame()

    RecordingEditorRenderMetrics.reset()
    let dragWallStart = ContinuousClock.now
    let dragClockStart = ContinuousClock.now
    model.beginInteractiveEdit()
    let totalEvents = 600
    let dragDuration = 5.0
    for i in 1...totalEvents {
        let targetElapsed = dragDuration * Double(i) / Double(totalEvents)
        let targetInstant = dragClockStart.advanced(by: .milliseconds(Int((targetElapsed * 1000.0).rounded())))
        let now = ContinuousClock.now
        if now < targetInstant {
            try await Task.sleep(for: now.duration(to: targetInstant))
        }
        // Smoothly sweep segment across [10.0, 18.0] (strictly inside free gap [4.0, 24.0]).
        let offset = sin(Double(i) * 0.04) * 3.5
        model.previewMoveSegment(id: dragSeg.id, toStartTime: dragStart + offset)
        if i % 2 == 0 {
            pumpFrame()
        }
    }
    model.commitInteractiveEdit(actionName: "Move Zoom Segment", undoManager: undoManager)
    pumpFrame()
    let dragWallElapsed = dragWallStart.duration(to: .now)
    let dragWallSec = Double(dragWallElapsed.components.seconds) + Double(dragWallElapsed.components.attoseconds) / 1e18
    print(RecordingEditorRenderMetrics.summary(label: "Segment drag 5s @ 120Hz (600 moves + commit)", wallSeconds: dragWallSec))
}
#endif

/// Generates an MP4 with two separate audio tracks so multi-track waveform mixing can be verified:
/// Track 1 plays `track1FirstHalfHz` for `[0, duration/2)` and `track1SecondHalfHz` for `[duration/2, duration]`;
/// Track 2 plays `track2FirstHalfHz` for `[0, duration/2)` and `track2SecondHalfHz` for `[duration/2, duration]`.
private func generateSyntheticDualAudioTrackMP4(
    at url: URL,
    durationSeconds: Double = 3.0,
    track1FirstHalfHz: Double,
    track1SecondHalfHz: Double,
    track2FirstHalfHz: Double,
    track2SecondHalfHz: Double
) async throws {
    let fm = FileManager.default
    if fm.fileExists(atPath: url.path(percentEncoded: false)) {
        try fm.removeItem(at: url)
    }
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let sampleRate = 48_000
    let audioSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 2,
        AVEncoderBitRateKey: 128_000,
    ]
    let track1Input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
    track1Input.expectsMediaDataInRealTime = false
    let track2Input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
    track2Input.expectsMediaDataInRealTime = false
    writer.add(track1Input)
    writer.add(track2Input)
    guard writer.startWriting() else {
        throw writer.error ?? NSError(domain: "DualAudioTrack", code: 1)
    }
    writer.startSession(atSourceTime: .zero)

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
    var formatDesc: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(
        allocator: kCFAllocatorDefault,
        asbd: &asbd,
        layoutSize: 0,
        layout: nil,
        magicCookieSize: 0,
        magicCookie: nil,
        extensions: nil,
        formatDescriptionOut: &formatDesc
    )

    let totalSamples = Int(durationSeconds * Double(sampleRate))
    let midpoint = totalSamples / 2
    let chunkSize = 1024
    var next1 = 0
    var next2 = 0
    var done1 = false
    var done2 = false

    while !done1 || !done2 {
        var progressed = false
        if !done1 && track1Input.isReadyForMoreMediaData {
            if next1 < totalSamples, let formatDesc {
                let count = min(chunkSize, totalSamples - next1)
                let freq = next1 < midpoint ? track1FirstHalfHz : track1SecondHalfHz
                if let buffer = makeToneSampleBuffer(
                    startSample: next1,
                    sampleCount: count,
                    sampleRate: sampleRate,
                    frequencyHz: freq,
                    formatDescription: formatDesc
                ) {
                    _ = track1Input.append(buffer)
                }
                next1 += count
            } else {
                track1Input.markAsFinished()
                done1 = true
            }
            progressed = true
        }
        if !done2 && track2Input.isReadyForMoreMediaData {
            if next2 < totalSamples, let formatDesc {
                let count = min(chunkSize, totalSamples - next2)
                let freq = next2 < midpoint ? track2FirstHalfHz : track2SecondHalfHz
                if let buffer = makeToneSampleBuffer(
                    startSample: next2,
                    sampleCount: count,
                    sampleRate: sampleRate,
                    frequencyHz: freq,
                    formatDescription: formatDesc
                ) {
                    _ = track2Input.append(buffer)
                }
                next2 += count
            } else {
                track2Input.markAsFinished()
                done2 = true
            }
            progressed = true
        }
        if !progressed {
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    writer.endSession(atSourceTime: CMTime(seconds: durationSeconds, preferredTimescale: 600))
    await writer.finishWriting()
    if writer.status != .completed {
        throw writer.error ?? NSError(domain: "DualAudioTrack", code: 2)
    }
}

private func testEditorPerformanceAndWaveformIssue83() async throws {
    print("Running testEditorPerformanceAndWaveformIssue83...")
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-issue83-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    // 1. Playback isolation + drag coalescing on a real 60 s 1080p fixture.
    #if MACSNAP_RENDER_METRICS
    do {
        let (masterURL, _, previewImage) = try await make60s1080pEditorFixture(in: tempDir)
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let model = RecordingEditorModel(masterVideoURL: masterURL, persistsToDisk: false)
        defer { model.tearDown(undoManager: undoManager) }
        await model.load()
        check(model.isLoaded, "#83: 60 s 1080p editor fixture loaded")

        for _ in 0..<200 where model.isLoadingMedia {
            try await Task.sleep(for: .milliseconds(25))
        }
        check(model.waveformStatus == .loaded, "#83: fixture waveform loaded")

        model.beginInteractiveEdit()
        model.previewTrimStart(1.0)
        model.previewTrimEnd(58.0)
        model.commitInteractiveEdit(actionName: "Trim", undoManager: undoManager)
        for seg in model.project.segments {
            model.deleteSegment(id: seg.id, undoManager: undoManager)
        }
        for start in [2.0, 14.0, 24.0, 34.0, 44.0, 52.0] {
            model.seek(to: start, exact: true)
            _ = model.addSegmentAtPlayhead(undoManager: undoManager)
        }

        let app = NSApplication.shared
        _ = app
        let size = CGSize(width: 1200, height: 760)
        let rootView = RecordingEditorWorkspaceView(
            model: model,
            previewSnapshotImage: previewImage,
            isInspectorVisible: true
        )
        .frame(width: size.width, height: size.height)

        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        defer { window.contentView = nil; window.close() }

        func pumpFrame() {
            hostingView.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date.now.addingTimeInterval(0.0005))
            hostingView.layoutSubtreeIfNeeded()
        }

        for _ in 0..<5 { pumpFrame() }

        // 1a. 10 s playback @ 30 Hz (no selection): only playhead + timecode re-evaluate.
        model.clearSelection()
        model.handlePeriodicTimeUpdate(seconds: 1.5, rate: 1.0)
        pumpFrame()
        RecordingEditorRenderMetrics.reset()
        for tick in 1...300 {
            model.handlePeriodicTimeUpdate(seconds: 1.5 + Double(tick) / 30.0, rate: 1.0)
            pumpFrame()
        }
        check(RecordingEditorRenderMetrics.workspaceBody == 0, "#83: playback does not re-evaluate workspace (got \(RecordingEditorRenderMetrics.workspaceBody))")
        check(RecordingEditorRenderMetrics.previewStageBody == 0, "#83: playback does not re-evaluate preview stage (got \(RecordingEditorRenderMetrics.previewStageBody))")
        check(RecordingEditorRenderMetrics.previewStatusBadgesBody == 0, "#83: in-trim playback does not re-evaluate status badges (got \(RecordingEditorRenderMetrics.previewStatusBadgesBody))")
        check(RecordingEditorRenderMetrics.previewFocusReticleBody == 0, "#83: playback without selection does not evaluate focus reticle (got \(RecordingEditorRenderMetrics.previewFocusReticleBody))")
        check(RecordingEditorRenderMetrics.transportBarBody == 0, "#83: playback does not re-evaluate transport bar (got \(RecordingEditorRenderMetrics.transportBarBody))")
        check(RecordingEditorRenderMetrics.transportTimecodeBody == 300, "#83: isolated timecode updates on 30 Hz playback (got \(RecordingEditorRenderMetrics.transportTimecodeBody))")
        check(RecordingEditorRenderMetrics.timelineBody == 0, "#83: playback does not re-evaluate timeline root (got \(RecordingEditorRenderMetrics.timelineBody))")
        check(RecordingEditorRenderMetrics.timelineRulerBody == 0, "#83: playback does not re-evaluate ruler (got \(RecordingEditorRenderMetrics.timelineRulerBody))")
        check(RecordingEditorRenderMetrics.timelineVideoStripBody == 0, "#83: playback does not re-evaluate filmstrip (got \(RecordingEditorRenderMetrics.timelineVideoStripBody))")
        check(RecordingEditorRenderMetrics.timelineAudioWaveformBody == 0, "#83: playback does not re-evaluate waveform canvas (got \(RecordingEditorRenderMetrics.timelineAudioWaveformBody))")
        check(RecordingEditorRenderMetrics.timelineZoomTrackBody == 0, "#83: playback does not re-evaluate zoom track (got \(RecordingEditorRenderMetrics.timelineZoomTrackBody))")
        check(RecordingEditorRenderMetrics.timelinePlayheadBody == 300, "#83: isolated playhead updates on 30 Hz playback (got \(RecordingEditorRenderMetrics.timelinePlayheadBody))")
        check(RecordingEditorRenderMetrics.inspectorBody == 0, "#83: playback does not re-evaluate inspector (got \(RecordingEditorRenderMetrics.inspectorBody))")

        // Verify crossing trim boundary still updates isPlayheadOutsideTrim and status badges.
        model.seek(to: 0.2, exact: true)
        pumpFrame()
        check(model.isPlayheadOutsideTrim, "#83: seeking before trim start marks playhead outside trim")
        check(RecordingEditorRenderMetrics.previewStatusBadgesBody == 1, "#83: crossing trim boundary updates isolated status badges")
        check(RecordingEditorRenderMetrics.previewStageBody == 0, "#83: crossing trim boundary does not invalidate preview stage")

        // 1b. 10 s playback @ 30 Hz (segment selected): stage/transport/timeline stay 0; only playhead/timecode/reticle update.
        model.selectSegment(model.project.segments[0].id)
        model.handlePeriodicTimeUpdate(seconds: 1.5, rate: 1.0)
        pumpFrame()
        RecordingEditorRenderMetrics.reset()
        for tick in 1...300 {
            model.handlePeriodicTimeUpdate(seconds: 1.5 + Double(tick) / 30.0, rate: 1.0)
            pumpFrame()
        }
        check(RecordingEditorRenderMetrics.previewStageBody == 0, "#83: playback with selection does not re-evaluate preview stage")
        check(RecordingEditorRenderMetrics.transportBarBody == 0, "#83: playback with selection does not re-evaluate transport bar")
        check(RecordingEditorRenderMetrics.timelineBody == 0, "#83: playback with selection does not re-evaluate timeline root")
        check(RecordingEditorRenderMetrics.timelineRulerBody == 0 && RecordingEditorRenderMetrics.timelineVideoStripBody == 0 && RecordingEditorRenderMetrics.timelineAudioWaveformBody == 0,
              "#83: playback with selection skips ruler, filmstrip, and waveform")
        check(RecordingEditorRenderMetrics.timelinePlayheadBody == 300 && RecordingEditorRenderMetrics.transportTimecodeBody == 300,
              "#83: playhead and timecode update during playback with selection")
        check(RecordingEditorRenderMetrics.previewFocusReticleBody == 300,
              "#83: isolated focus reticle tracks playback when a segment is selected")

        // 1c. Synchronous drag burst coalescing + full rebuild on commit + zero idle work.
        model.pause()
        model.seek(to: 15.0, exact: true)
        let dragSeg = model.project.segments[1]
        let dragOrigin = dragSeg.startTime
        model.selectSegment(dragSeg.id)
        pumpFrame()

        RecordingEditorRenderMetrics.reset()
        model.beginInteractiveEdit()
        for i in 1...40 {
            model.previewMoveSegment(id: dragSeg.id, toStartTime: dragOrigin + Double(i) * 0.05)
        }
        check(model.isLiveCompositionCoalescePending, "#83: drag burst queues a coalesced composition rebuild")
        check(RecordingEditorRenderMetrics.liveCompositionUpdateCount == 0,
              "#83: 40 synchronous drag moves coalesce without rebuilding immediately (got \(RecordingEditorRenderMetrics.liveCompositionUpdateCount))")
        model.commitInteractiveEdit(actionName: "Move Zoom Segment", undoManager: undoManager)
        check(RecordingEditorRenderMetrics.liveCompositionUpdateCount == 1,
              "#83: commit performs exactly 1 full composition rebuild (got \(RecordingEditorRenderMetrics.liveCompositionUpdateCount))")
        check(!model.isLiveCompositionCoalescePending, "#83: no coalesced task remains after commit")
        checkApprox(model.renderPlan?.segments[1].startTime ?? -1, dragOrigin + 2.0, tolerance: 1e-4,
                    "#83: committed renderPlan reflects final dragged segment position")

        // Drag out and back to original start -> commit flushes renderPlan back to original start even though project == previousProject.
        let beforeDragBackStart = model.project.segments[1].startTime
        RecordingEditorRenderMetrics.reset()
        model.beginInteractiveEdit()
        model.previewMoveSegment(id: dragSeg.id, toStartTime: beforeDragBackStart + 1.0)
        try await Task.sleep(for: .milliseconds(25)) // allow one coalesced frame rebuild at +1.0
        checkApprox(model.renderPlan?.segments[1].startTime ?? -1, beforeDragBackStart + 1.0, tolerance: 1e-4,
                    "#83: coalesced drag frame rebuild updates renderPlan")
        model.previewMoveSegment(id: dragSeg.id, toStartTime: beforeDragBackStart)
        model.commitInteractiveEdit(actionName: "Move Zoom Segment", undoManager: undoManager)
        checkApprox(model.renderPlan?.segments[1].startTime ?? -1, beforeDragBackStart, tolerance: 1e-4,
                    "#83: committing a drag back to origin flushes stale coalesced renderPlan")
        check(!model.isLiveCompositionCoalescePending, "#83: no pending task after drag-back commit")

        // 1d. Real-time 120 Hz drag over ~0.5 s (60 moves + commit) stays <= 1 rebuild per display frame.
        RecordingEditorRenderMetrics.reset()
        let burstStart = ContinuousClock.now
        model.beginInteractiveEdit()
        let dragCount = 60
        for i in 1...dragCount {
            let targetInstant = burstStart.advanced(by: .milliseconds(Int((500.0 * Double(i) / Double(dragCount)).rounded())))
            let now = ContinuousClock.now
            if now < targetInstant {
                try await Task.sleep(for: now.duration(to: targetInstant))
            }
            let offset = sin(Double(i) * 0.12) * 1.5
            model.previewMoveSegment(id: dragSeg.id, toStartTime: beforeDragBackStart + offset)
            if i % 2 == 0 { pumpFrame() }
        }
        model.commitInteractiveEdit(actionName: "Move Zoom Segment", undoManager: undoManager)
        pumpFrame()
        check(RecordingEditorRenderMetrics.liveCompositionUpdateCount <= 35,
              "#83: 60 moves at 120 Hz over 0.5 s coalesce to <= 1 rebuild/display frame (got \(RecordingEditorRenderMetrics.liveCompositionUpdateCount))")
        check(RecordingEditorRenderMetrics.previewStageBody == 0, "#83: segment drag does not re-evaluate preview stage")
        check(RecordingEditorRenderMetrics.transportBarBody == 0, "#83: segment drag does not re-evaluate transport bar")
        check(RecordingEditorRenderMetrics.timelineRulerBody <= 1 && RecordingEditorRenderMetrics.timelineVideoStripBody <= 1 && RecordingEditorRenderMetrics.timelineAudioWaveformBody <= 1,
              "#83: segment drag skips ruler, filmstrip, and waveform canvas")

        // 1e. Slider drag coalescing (padding / corner radius / shadow / zoom level) + idle verification.
        model.setFrameStyleEnabled(true, undoManager: undoManager)
        RecordingEditorRenderMetrics.reset()
        model.beginInteractiveEdit()
        for step in 1...20 {
            model.previewFramePadding(Double(step) * 0.008)
            model.previewFrameCornerRadius(Double(step))
            model.previewFrameShadowRadius(Double(step) * 1.5)
            model.setSegmentZoomLevel(1.2 + Double(step) * 0.05, for: dragSeg.id, undoManager: undoManager, isInteractive: true)
        }
        model.commitInteractiveEdit(actionName: "Adjust Frame", undoManager: undoManager)
        check(RecordingEditorRenderMetrics.liveCompositionUpdateCount == 1,
              "#83: 80 synchronous slider preview calls coalesce to 1 commit rebuild (got \(RecordingEditorRenderMetrics.liveCompositionUpdateCount))")
        check(!model.isLiveCompositionCoalescePending, "#83: slider commit leaves no pending task")

        let countAtIdle = RecordingEditorRenderMetrics.liveCompositionUpdateCount
        try await Task.sleep(for: .milliseconds(50))
        check(RecordingEditorRenderMetrics.liveCompositionUpdateCount == countAtIdle,
              "#83: paused & idle editor performs 0 background composition updates")
    }
    #endif

    // 2. Waveform unavailable state (no infinite "Loading audio…") + SF Symbol check.
    do {
        check(
            NSImage(systemSymbolName: "waveform.slash", accessibilityDescription: nil) != nil,
            "#83: waveform.slash SF Symbol exists on macOS"
        )
        let dummyURL = tempDir.appending(path: "WaveformStates.mp4")
        let model = RecordingEditorModel(masterVideoURL: dummyURL, persistsToDisk: false)
        defer { model.tearDown() }

        model.configureForTesting(duration: 10.0, waveformSamples: [], hasAudioTrack: false, isLoadingMedia: false)
        check(model.waveformStatus == .noAudio, "#83: no audio track -> .noAudio")

        model.configureForTesting(duration: 10.0, waveformSamples: [], hasAudioTrack: true, isLoadingMedia: true)
        check(model.waveformStatus == .loading, "#83: audio track while loading -> .loading")

        model.configureForTesting(duration: 10.0, waveformSamples: [], hasAudioTrack: true, isLoadingMedia: false)
        check(model.waveformStatus == .unavailable, "#83: audio track with empty/failed waveform after load -> .unavailable")

        let unavailableImageURL = tempDir.appending(path: "waveform-unavailable.png")
        try renderOffscreenView(
            RecordingTimelineView(model: model),
            size: CGSize(width: 720, height: 180),
            appearance: .darkAqua,
            to: unavailableImageURL
        )
        check(fm.fileExists(atPath: unavailableImageURL.path(percentEncoded: false)), "#83: unavailable waveform timeline renders cleanly offscreen")

        model.configureForTesting(duration: 10.0, waveformSamples: [0.2, 0.8, 0.4], hasAudioTrack: true, isLoadingMedia: false)
        check(model.waveformStatus == .loaded, "#83: non-empty waveform -> .loaded")

        let missingURL = tempDir.appending(path: "nonexistent-audio.mp4")
        let failedWave = await RecordingAudioWaveformGenerator.generate(for: missingURL, bucketCount: 40)
        check(failedWave.isEmpty, "#83: waveform generation returns empty on missing/unreadable file")
    }

    // 3. Multi-track audio waveform: combines all separate audio tracks instead of only the first.
    do {
        let dualURL = tempDir.appending(path: "DualAudioTracks.mp4")
        try await generateSyntheticDualAudioTrackMP4(
            at: dualURL,
            durationSeconds: 3.0,
            track1FirstHalfHz: 440.0,
            track1SecondHalfHz: 0.0,
            track2FirstHalfHz: 0.0,
            track2SecondHalfHz: 880.0
        )
        let dualAsset = AVURLAsset(url: dualURL)
        let audioTracks = try await dualAsset.loadTracks(withMediaType: .audio)
        check(audioTracks.count == 2, "#83: synthetic fixture contains 2 separate audio tracks (got \(audioTracks.count))")

        let waveform = await RecordingAudioWaveformGenerator.generate(for: dualURL, bucketCount: 60)
        check(waveform.count == 60, "#83: dual-track waveform generated 60 buckets (got \(waveform.count))")
        let firstHalfMax = waveform[2..<25].max() ?? 0.0
        let secondHalfMax = waveform[35..<58].max() ?? 0.0
        check(firstHalfMax > 0.5, "#83: dual-track waveform captures track 1 energy in first half (got \(firstHalfMax))")
        check(secondHalfMax > 0.5, "#83: dual-track waveform captures track 2 energy in second half (got \(secondHalfMax))")

        // Also verify silent track 1 + audible track 2 still draws track 2's energy.
        let silentFirstURL = tempDir.appending(path: "SilentFirstTrack.mp4")
        try await generateSyntheticDualAudioTrackMP4(
            at: silentFirstURL,
            durationSeconds: 2.0,
            track1FirstHalfHz: 0.0,
            track1SecondHalfHz: 0.0,
            track2FirstHalfHz: 440.0,
            track2SecondHalfHz: 440.0
        )
        let silentFirstWave = await RecordingAudioWaveformGenerator.generate(for: silentFirstURL, bucketCount: 40)
        check(silentFirstWave.count == 40, "#83: silent-first dual-track waveform generated 40 buckets")
        let midPeak = silentFirstWave[4..<36].max() ?? 0.0
        check(midPeak > 0.5, "#83: silent track 1 + audible track 2 draws track 2 waveform (got \(midPeak))")
    }
}

// MARK: - Issue #94: Smart Pacing Engine (idle detection + retime plan)

private func pacingSyntheticLog(
    duration: Double,
    movingSpans: [ClosedRange<Double>],
    events: [RecordingEventLog.InputEvent] = [],
    keyTimingEnabled: Bool = true,
    jitter: Double = 0.0
) -> RecordingEventLog {
    var samples: [RecordingEventLog.CursorSample] = []
    var x = 400.0
    var t = 0.0
    var index = 0
    while t <= duration {
        if movingSpans.contains(where: { $0.contains(t) }) {
            x += 6.0
        }
        let wobble = jitter == 0 ? 0.0 : (index % 2 == 0 ? jitter : -jitter)
        samples.append(.init(t: t, x: x + wobble, y: 300.0 - wobble, inside: true))
        index += 1
        t = Double(index) / 60.0
    }
    let base = makeTestLog(duration: duration, cursorSamples: samples, events: events)
    return RecordingEventLog(
        createdAt: base.createdAt,
        videoFileName: "Quarterly report.mp4",
        source: base.source,
        video: base.video,
        audio: base.audio,
        keyTimingEnabled: keyTimingEnabled,
        cursorSamples: samples,
        events: events,
        geometryUpdates: base.geometryUpdates
    )
}

private func pacingRangesAvoidEvents(
    _ ranges: [RecordingIdleRange],
    log: RecordingEventLog,
    margin: Double
) -> Bool {
    let times = log.events.map(\.timestamp) + (log.shortcutEvents ?? []).map(\.t)
    return ranges.allSatisfy { range in
        times.allSatisfy { $0 <= range.start - margin + 1e-9 || $0 >= range.end + margin - 1e-9 }
    }
}

private func testPacingIdleDetectionFixturesIssue94() throws {
    print("Running testPacingIdleDetectionFixturesIssue94...")
    let detector = RecordingIdleDetector()
    let urls = try FileManager.default
        .contentsOfDirectory(at: recordingFixturesDirectory(), includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasSuffix(".events.json") }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    check(urls.count >= 7, "pacing: expected all recorded fixtures, found \(urls.count)")
    // Pinned output with default settings (key timing is off in every recorded sidecar).
    let expected: [String: [RecordingIdleRange]] = [
        "cross-screen-wide-33s": [RecordingIdleRange(start: 0.0, end: 2.70)],
        "finder-scroll-read-31s": [RecordingIdleRange(start: 27.02, end: 31.16)],
        "finder-tutorial-clicks-25s": [],
        "panel-hover-clicks-29s": [],
        "textedit-typing-27s": [],
        "topbar-hover-nav-26s": [],
        "window-mode-clicks-16s": [],
    ]

    for url in urls {
        let name = url.lastPathComponent.replacingOccurrences(of: ".events.json", with: "")
        let log = try RecordingEventLog.decodeJSON(Data(contentsOf: url))
        let clock = ContinuousClock()
        var ranges: [RecordingIdleRange] = []
        let elapsed = clock.measure { ranges = detector.detect(in: log) }
        let again = detector.detect(in: log)
        check(ranges == again, "\(name): detection is deterministic")
        if let pinned = expected[name] {
            check(
                ranges.count == pinned.count && zip(ranges, pinned).allSatisfy { abs($0.start - $1.start) < 0.01 && abs($0.end - $1.end) < 0.01 },
                "\(name): ranges match pinned expectation (got \(ranges))"
            )
        }
        check(ranges.allSatisfy { $0.duration >= RecordingIdleDetector.defaultMinIdleDuration - 1e-9 }, "\(name): every range ≥ 2 s")
        check(ranges.allSatisfy { $0.start >= 0 && $0.end <= log.video.duration }, "\(name): ranges inside video")
        check(zip(ranges, ranges.dropFirst()).allSatisfy { $0.end < $1.start }, "\(name): ranges sorted, disjoint")
        check(pacingRangesAvoidEvents(ranges, log: log, margin: RecordingIdleDetector.defaultSafetyMargin), "\(name): no range contains or touches a click/key (0.3 s margin)")
        let ms = Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
        let summary = ranges.map { String(format: "%.2f–%.2f", $0.start, $0.end) }.joined(separator: ", ")
        print(String(format: "  pacing %@ (%.1fs): %d idle range(s) in %.2f ms [%@]", name, log.video.duration, ranges.count, ms, summary))

        if name == "textedit-typing-27s" {
            // Click into TextEdit at 4.32 s, typing until the pointer moves again at ~20.5 s.
            // Key timing is off in this sidecar, so typing must be inferred from the click.
            let typingBurst = RecordingIdleRange(start: 4.32, end: 20.5)
            check(!ranges.contains { $0.overlaps(typingBurst) }, "\(name): no idle range inside the typing burst (got \(summary))")
            let blind = RecordingIdleDetector(assumesTypingAfterClickWithoutKeyTiming: false).detect(in: log)
            check(blind.contains { $0.overlaps(typingBurst) }, "\(name): without the fallback the typing burst would look idle (guard is load-bearing)")
        }
    }
}

private func testPacingIdleDetectionRulesIssue94() {
    print("Running testPacingIdleDetectionRulesIssue94...")
    let detector = RecordingIdleDetector()

    // Jitter below threshold still counts as idle.
    let jittery = pacingSyntheticLog(duration: 10, movingSpans: [0...2, 7...10], jitter: 1.0)
    let jitterRanges = detector.detect(in: jittery)
    check(jitterRanges.count == 1, "jitter: one idle range (got \(jitterRanges))")
    if let range = jitterRanges.first {
        checkApprox(range.start, 2.0, tolerance: 0.05, "jitter: idle starts when motion stops")
        checkApprox(range.end, 7.0, tolerance: 0.05, "jitter: idle ends when motion resumes")
    }

    // Short stillness (< 2 s) is not idle.
    let short = pacingSyntheticLog(duration: 6, movingSpans: [0...2, 3.5...6])
    check(detector.detect(in: short).isEmpty, "short stillness below 2 s is not idle")

    // Key events split idle and keep the 0.3 s margin.
    let keyed = pacingSyntheticLog(duration: 12, movingSpans: [0...1, 11...12], events: [.keyDown(t: 6.0)])
    let keyRanges = detector.detect(in: keyed)
    check(keyRanges.count == 2, "key splits idle into two ranges (got \(keyRanges))")
    if keyRanges.count == 2 {
        checkApprox(keyRanges[0].end, 5.7, tolerance: 1e-9, "margin before key")
        checkApprox(keyRanges[1].start, 6.3, tolerance: 1e-9, "margin after key")
    }

    // Click margin, and with key timing on there is no post-click typing assumption.
    let clicked = pacingSyntheticLog(
        duration: 12,
        movingSpans: [0...1, 11...12],
        events: [
            .mouseDown(t: 4.0, x: 400, y: 300, button: .left, clickCount: 1, inside: true),
            .mouseUp(t: 4.1, x: 400, y: 300, button: .left, inside: true),
        ]
    )
    let clickRanges = detector.detect(in: clicked)
    check(clickRanges.count == 2, "click splits idle with key timing on (got \(clickRanges))")
    check(pacingRangesAvoidEvents(clickRanges, log: clicked, margin: 0.3), "click margin kept")

    // Same log without key timing: stillness after the click is assumed typing.
    let clickedNoKeys = pacingSyntheticLog(
        duration: 12,
        movingSpans: [0...1, 11...12],
        events: clicked.events,
        keyTimingEnabled: false
    )
    let noKeyRanges = detector.detect(in: clickedNoKeys)
    check(noKeyRanges.count == 1 && (noKeyRanges.first?.end ?? 99) <= 3.7 + 1e-9, "post-click stillness kept when key timing is off (got \(noKeyRanges))")

    // Mic activity overlapping a range drops it whole; non-overlapping speech keeps it.
    let quiet = pacingSyntheticLog(duration: 12, movingSpans: [0...1, 5...6, 11...12])
    check(detector.detect(in: quiet).count == 2, "two idle gaps without speech")
    let spoken = detector.detect(in: quiet, micActivity: [RecordingIdleRange(start: 2.5, end: 3.0)])
    check(spoken.count == 1 && (spoken.first?.start ?? 0) > 5.0, "speech drops the overlapping idle range (got \(spoken))")
    let speechInBusy = detector.detect(in: quiet, micActivity: [RecordingIdleRange(start: 5.2, end: 5.8)])
    check(speechInBusy.count == 2, "speech in a busy stretch drops nothing")

    // Empty / degenerate logs.
    check(detector.detect(in: makeTestLog(duration: 0)).isEmpty, "zero-duration log has no idle")
    check(detector.detect(in: makeTestLog(duration: 5)) == [RecordingIdleRange(start: 0, end: 5)], "log without input is one idle range")
}

private func testPacingPlanMappingIssue94() throws {
    print("Running testPacingPlanMappingIssue94...")
    // Synthetic log: activity 0–3, 8–12, 16–20; known idle gaps 3–8 and 12–16 (9 s total).
    let log = pacingSyntheticLog(duration: 20, movingSpans: [0...3, 8...12, 16...20])
    let detected = RecordingIdleDetector().detect(in: log)
    check(detected.count == 2, "synthetic: two idle gaps detected (got \(detected))")
    let known = [RecordingIdleRange(start: 3, end: 8), RecordingIdleRange(start: 12, end: 16)]
    for (lhs, rhs) in zip(detected, known) {
        checkApprox(lhs.start, rhs.start, tolerance: 0.05, "synthetic gap start")
        checkApprox(lhs.end, rhs.end, tolerance: 0.05, "synthetic gap end")
    }

    let off = RecordingPacingPlan(mode: .off, ranges: known, sourceDuration: 20)
    let speed = RecordingPacingPlan(mode: .speedUp(factor: RecordingPacingMode.defaultSpeedUpFactor), ranges: known, sourceDuration: 20)
    let cut = RecordingPacingPlan(mode: .cut, ranges: known, sourceDuration: 20)
    checkApprox(off.outputDuration, 20, "off keeps duration")
    checkApprox(speed.outputDuration, 20 - 9 * 0.75, "4× speed-up output duration")
    checkApprox(cut.outputDuration, 11, "cut output duration")
    checkApprox(
        RecordingPacingPlan(mode: .cut, ranges: detected, sourceDuration: 20).outputDuration,
        11, tolerance: 0.1, "cut duration from detected ranges"
    )
    checkApprox(speed.outputTime(forSourceTime: 8), 3 + 5.0 / 4.0, "speed-up maps range end")
    checkApprox(cut.outputTime(forSourceTime: 10), 5, "cut shifts later time")
    checkApprox(cut.outputTime(forSourceTime: 5), 3, "time inside cut collapses to cut point")
    checkApprox(cut.sourceTime(forOutputTime: 3), 3, "cut point maps back to cut start")

    for plan in [off, speed, cut] {
        var maxError = 0.0
        var monotonic = true
        var previousOutput = -1.0
        var previousSource = -1.0
        var t = 0.0
        while t <= 20.0 + 1e-9 {
            let output = plan.outputTime(forSourceTime: t)
            monotonic = monotonic && output >= previousOutput - 1e-12
            previousOutput = output
            if !plan.isCut(sourceTime: t) {
                maxError = max(maxError, abs(plan.sourceTime(forOutputTime: output) - t))
            }
            t += 0.001
        }
        var o = 0.0
        while o <= plan.outputDuration + 1e-9 {
            let source = plan.sourceTime(forOutputTime: o)
            monotonic = monotonic && source >= previousSource - 1e-12
            previousSource = source
            o += 0.001
        }
        check(maxError < 0.001, "\(plan.mode): source→output→source within 1 ms (max \(maxError))")
        check(monotonic, "\(plan.mode): mappings are monotonic")
        checkApprox(plan.sourceTime(forOutputTime: plan.outputDuration), 20, "\(plan.mode): output end maps to source end")
    }

    // Sanitizing and Codable.
    check(RecordingPacingMode.speedUp(factor: 0.5).sanitized == .speedUp(factor: 1), "factor < 1 clamps to 1")
    check(RecordingPacingMode.speedUp(factor: .nan).sanitized == .speedUp(factor: 4), "non-finite factor falls back to 4")
    let messy = RecordingPacingPlan(
        mode: .cut,
        ranges: [RecordingIdleRange(start: 15, end: 25), RecordingIdleRange(start: -2, end: 1), RecordingIdleRange(start: 0.5, end: 2)],
        sourceDuration: 20
    )
    check(messy.ranges == [RecordingIdleRange(start: 0, end: 2), RecordingIdleRange(start: 15, end: 20)], "ranges are clamped, sorted, merged")
    for plan in [off, speed, cut, messy] {
        let data = try JSONEncoder().encode(plan)
        check(try JSONDecoder().decode(RecordingPacingPlan.self, from: data) == plan, "\(plan.mode): plan Codable round-trip")
    }
    let tampered = Data(#"{"mode":{"speedUp":{"factor":-3}},"sourceDuration":10,"ranges":[{"start":6,"end":2}]}"#.utf8)
    let decoded = try JSONDecoder().decode(RecordingPacingPlan.self, from: tampered)
    check(decoded.mode == .speedUp(factor: 1) && decoded.ranges.isEmpty, "decoding sanitizes factor and inverted ranges")
}

private func testPacingRemapZoomAndShortcutsIssue94() {
    print("Running testPacingRemapZoomAndShortcutsIssue94...")
    let known = [RecordingIdleRange(start: 3, end: 8), RecordingIdleRange(start: 12, end: 16)]
    let cut = RecordingPacingPlan(mode: .cut, ranges: known, sourceDuration: 20)
    let speed = RecordingPacingPlan(mode: .speedUp(factor: 4), ranges: known, sourceDuration: 20)
    let focus = ZoomFocusPoint(x: 0.5, y: 0.5)

    let inside = ZoomSegment(startTime: 4, endTime: 7, zoomLevel: 2, focus: focus)
    let spanning = ZoomSegment(
        startTime: 2,
        endTime: 10,
        zoomLevel: 2,
        focus: focus,
        focusKeyframes: [
            ZoomFocusKeyframe(time: 2, focus: focus),
            ZoomFocusKeyframe(time: 5, focus: ZoomFocusPoint(x: 0.3, y: 0.3)),
            ZoomFocusKeyframe(time: 9, focus: ZoomFocusPoint(x: 0.7, y: 0.7)),
        ]
    )
    let after = ZoomSegment(startTime: 17, endTime: 19, zoomLevel: 1.5, focus: focus)

    let cutSegments = cut.remapped([inside, spanning, after])
    check(cutSegments.count == 2, "cut: segment fully inside a cut is dropped")
    check(cutSegments.allSatisfy { $0.startTime <= $0.endTime }, "cut: no inverted segment")
    if cutSegments.count == 2 {
        check(cutSegments[0].id == spanning.id, "cut: ids preserved")
        checkApprox(cutSegments[0].startTime, 2, "cut: spanning start")
        checkApprox(cutSegments[0].endTime, 5, "cut: spanning end shifts by cut length")
        check(cutSegments[0].focusKeyframes.map(\.time) == [2, 3, 4], "cut: keyframe in cut collapses to cut point, order kept")
        checkApprox(cutSegments[1].startTime, 8, "cut: later segment shifted by both cuts")
        checkApprox(cutSegments[1].endTime, 10, "cut: later segment keeps its length")
    }

    let speedSegments = speed.remapped([inside, spanning, after])
    check(speedSegments.count == 3, "speed-up keeps every segment")
    if speedSegments.count == 3 {
        checkApprox(speedSegments[0].endTime - speedSegments[0].startTime, 0.75, "speed-up shortens a segment inside a range")
        check(speedSegments.allSatisfy { $0.startTime < $0.endTime }, "speed-up: no inverted segment")
    }

    let shortcuts = [
        RecordingEventLog.ShortcutEvent(t: 1.0, display: "⌘S"),
        RecordingEventLog.ShortcutEvent(t: 5.0, display: "⌘C"),
        RecordingEventLog.ShortcutEvent(t: 10.0, display: "⌘V"),
    ]
    let cutShortcuts = cut.remapped(shortcuts)
    check(cutShortcuts.map(\.display) == ["⌘S", "⌘V"], "cut: shortcut inside a cut is dropped")
    check(cutShortcuts.map(\.t) == [1.0, 5.0], "cut: shortcut times remapped")
    let overlay = ShortcutOverlayTimeline(events: cutShortcuts)
    check(overlay.cues.map(\.startTime) == [1.0, 5.0], "overlay timeline built from remapped events uses output time")
    let speedShortcuts = speed.remapped(shortcuts)
    check(speedShortcuts.count == 3, "speed-up keeps shortcuts")
    checkApprox(speedShortcuts.last?.t ?? 0, 10 - 5 * 0.75, "speed-up shortcut time")
    check(RecordingPacingPlan(mode: .off, ranges: known, sourceDuration: 20).remapped(shortcuts) == shortcuts, "off leaves shortcuts untouched")
}

private func testPacingEngineIssue94() throws {
    try testPacingIdleDetectionFixturesIssue94()
    testPacingIdleDetectionRulesIssue94()
    try testPacingPlanMappingIssue94()
    testPacingRemapZoomAndShortcutsIssue94()
}

// MARK: - Issue #95: Scroll-capture stitching engine
// Fixture drawing lives in scripts/scroll-stitch-fixtures.swift.

/// `hinted` passes the true scroll since the last stitched frame ± 15%, as the capture UI will.
private func runScrollScene(
    _ scene: ScrollFixtureScene, offsets: [Int], blinkCaret: Bool = false, config: ScrollStitcherConfig = .default,
    hinted: Bool = false
) -> (results: [ScrollStitchAppendResult], stitcher: ScrollStitcher) {
    var stitcher = ScrollStitcher(config: config)
    var results: [ScrollStitchAppendResult] = []
    var lastStitched = offsets.first ?? 0
    for (index, offset) in offsets.enumerated() {
        let result = autoreleasepool {
            stitcher.append(
                frame: scene.frame(at: offset, caretVisible: blinkCaret && index % 2 == 0, tick: index),
                expectedDelta: hinted && index > 0 ? scrollFixtureHint(offset - lastStitched) : nil
            )
        }
        if case .appended = result { lastStitched = offset }
        results.append(result)
    }
    return (results, stitcher)
}

/// Every frame after the first appends exactly its scroll delta.
private func scrollResultsAppendedExactly(_ results: [ScrollStitchAppendResult], offsets: [Int], _ name: String) -> Bool {
    var exact = true
    for index in 1..<offsets.count where results[index] != .appended(newRows: offsets[index] - offsets[index - 1]) {
        print("  \(name): frame \(index) at \(offsets[index]) -> \(results[index]), expected +\(offsets[index] - offsets[index - 1])")
        exact = false
    }
    return exact
}

/// No frame is glued at a wrong delta: each `.appended` matches the scroll since the last stitched frame.
private func scrollResultsNeverMisglue(_ results: [ScrollStitchAppendResult], offsets: [Int], _ name: String) -> Bool {
    var lastStitched = offsets[0]
    var clean = true
    for index in 1..<offsets.count {
        guard case .appended(let rows) = results[index] else { continue }
        if rows != offsets[index] - lastStitched {
            print("  \(name): frame \(index) at \(offsets[index]) glued +\(rows), true scroll +\(offsets[index] - lastStitched)")
            clean = false
        }
        lastStitched = offsets[index]
    }
    return clean
}

/// Pixels of `page` rows `0..<rows`, for scenes without bars.
private func scrollPageTopRGBA(_ page: CGImage, rows: Int) -> [UInt8] {
    scrollFixtureRGBA(page.cropping(to: CGRect(x: 0, y: 0, width: page.width, height: rows))!)
}

func testScrollStitcherIssue95() {
    print("Running testScrollStitcherIssue95...")
    let width = 720
    let frameHeight = 640
    let headerHeight = 60
    let footerHeight = 40
    let pageHeight = 6_200
    let page = makeScrollFixturePage(width: width, height: pageHeight, seed: 95)
    let header = makeScrollFixtureBar(width: width, height: headerHeight, hue: 0.2)
    let footer = makeScrollFixtureBar(width: width, height: footerHeight, hue: 0.8)
    let scene = ScrollFixtureScene(page: page, frameHeight: frameHeight, header: header, footer: footer)
    let contentHeight = scene.contentHeight

    // Uneven scroll deltas stitch back pixel-exact, header and footer kept once.
    let offsets = scrollFixtureOffsets(
        deltas: [137, 412, 63, 290, 430, 88, 233, 9, 365],
        pageHeight: pageHeight,
        contentHeight: contentHeight
    )
    let (results, stitcher) = runScrollScene(scene, offsets: offsets)
    check(results.first == .appended(newRows: frameHeight), "#95 first frame appended whole")
    check(scrollResultsAppendedExactly(results, offsets: offsets, "uneven"), "#95 every scrolled frame appends exactly its scroll delta")
    check(stitcher.stickyHeaderRows == headerHeight, "#95 sticky header detected as 60 rows (got \(String(describing: stitcher.stickyHeaderRows)))")
    check(stitcher.stickyFooterRows == footerHeight, "#95 sticky footer detected as 40 rows (got \(String(describing: stitcher.stickyFooterRows)))")
    let fullHeight = headerHeight + pageHeight + footerHeight
    let expectedContext = scrollFixtureContext(width: width, height: fullHeight)
    expectedContext.draw(footer, in: CGRect(x: 0, y: 0, width: width, height: footerHeight))
    expectedContext.draw(page, in: CGRect(x: 0, y: footerHeight, width: width, height: pageHeight))
    expectedContext.draw(header, in: CGRect(x: 0, y: footerHeight + pageHeight, width: width, height: headerHeight))
    if let stitched = stitcher.result() {
        check(stitched.height == fullHeight, "#95 stitched height \(stitched.height) == \(fullHeight)")
        check(
            stitched.height == fullHeight && scrollFixtureRGBA(stitched) == scrollFixtureRGBA(expectedContext.makeImage()!),
            "#95 stitched page is pixel-exact (\(offsets.count) frames, header once, footer once)"
        )
    } else {
        check(false, "#95 stitcher returns an image")
    }

    // A frame with no scroll is skipped and the next scrolled frame still stitches.
    var duplicate = ScrollStitcher()
    _ = duplicate.append(frame: scene.frame(at: 0))
    check(duplicate.append(frame: scene.frame(at: 0)) == .skippedNoScroll, "#95 unscrolled duplicate frame skipped before sticky rows are known")
    check(duplicate.append(frame: scene.frame(at: 200)) == .appended(newRows: 200), "#95 scrolled frame after a duplicate appends")
    check(duplicate.append(frame: scene.frame(at: 200)) == .skippedNoScroll, "#95 unscrolled duplicate frame skipped after sticky rows are known")
    check(duplicate.stitchedHeight == frameHeight + 200, "#95 skipped frames add no rows")

    // A frame without overlap is flagged, not glued; matching resumes from the last good frame.
    var gap = ScrollStitcher()
    _ = gap.append(frame: scene.frame(at: 0))
    _ = gap.append(frame: scene.frame(at: 150))
    check(gap.append(frame: scene.frame(at: 150 + contentHeight + 300)) == .noOverlap, "#95 frame past the previous one is flagged as no overlap")
    check(gap.stitchedHeight == frameHeight + 150, "#95 no-overlap frame adds no rows")
    check(gap.append(frame: scene.frame(at: 400)) == .appended(newRows: 250), "#95 stitching resumes after a no-overlap frame")
    var unrelated = ScrollStitcher()
    _ = unrelated.append(frame: scene.frame(at: 0))
    let otherPage = makeScrollFixturePage(width: width, height: frameHeight, seed: 7)
    check(unrelated.append(frame: otherPage) == .noOverlap, "#95 unrelated content is flagged as no overlap")
    check(unrelated.append(frame: page.cropping(to: CGRect(x: 0, y: 0, width: 100, height: 100))!) == .invalidFrame, "#95 frame of another size is rejected")

    // Height cap stops appending.
    var capped = ScrollStitcher(config: ScrollStitcherConfig(maxOutputHeight: 1_500))
    var capResult = ScrollStitchAppendResult.appended(newRows: 0)
    var cappedOffset = 0
    while capResult != .heightLimitReached, cappedOffset < pageHeight - contentHeight {
        capResult = capped.append(frame: scene.frame(at: cappedOffset))
        cappedOffset += 300
    }
    check(capResult == .heightLimitReached, "#95 height cap reported")
    check(capped.isHeightLimitReached && capped.stitchedHeight <= 1_500, "#95 stitched height stays under the cap (\(capped.stitchedHeight))")
    check(capped.append(frame: scene.frame(at: cappedOffset)) == .heightLimitReached, "#95 frames after the cap are refused")
    check(capped.result()?.height == capped.stitchedHeight, "#95 capped result is still available")

    testScrollStitcherHardContentIssue95()
    testScrollStitcherChangingOverlaysIssue95()
    testScrollStitcherRealisticPagesIssue95()
    testScrollStitcherReanchorIssue95()
    testScrollStitcherRound3Issue95()
    testScrollStitcherRepeatingPagesIssue95()
    testScrollStitcherFloatingChromeIssue95()
    testScrollStitcherPerformanceIssue95()
}

/// Blank, repeating and sparse content: stitched exactly or reported as ambiguous, never misglued.
private func testScrollStitcherHardContentIssue95() {
    // 1500 px blank stretch on 1440×900 frames.
    let blankPage = makeScrollFixturePage(width: 1_440, height: 5_000, seed: 1_500) { !(1_800..<3_300).contains($0) }
    let blankScene = ScrollFixtureScene(page: blankPage, frameHeight: 900)
    let blankOffsets = scrollFixtureOffsets(deltas: [300], pageHeight: 5_000, contentHeight: 900)
    let blank = runScrollScene(blankScene, offsets: blankOffsets)
    check(scrollResultsNeverMisglue(blank.results, offsets: blankOffsets, "blank stretch"), "#95 blank stretch never glues at a wrong delta")
    check(blank.results.contains(.ambiguousOverlap), "#95 blank stretch reports an ambiguous overlap instead of skipping")

    // Identical 44 px list rows: every 44 px shift fits.
    let listPage = makeScrollFixtureListPage(width: 1_440, height: 5_000)
    let listOffsets = scrollFixtureOffsets(deltas: [300, 455, 210], pageHeight: 5_000, contentHeight: 900)
    let list = runScrollScene(ScrollFixtureScene(page: listPage, frameHeight: 900), offsets: listOffsets)
    check(scrollResultsNeverMisglue(list.results, offsets: listOffsets, "identical rows"), "#95 identical list rows never glue at a wrong delta")
    check(list.results.dropFirst().allSatisfy { $0 == .ambiguousOverlap }, "#95 identical list rows report ambiguous overlaps (\(list.results))")

    // Sparse 2880×1800 page: a 60 px text block every 1400 px.
    let sparseOffsets = (0...12).map { $0 * 400 }
    let sparsePage = makeScrollFixturePage(width: 2_880, height: 1_800 + sparseOffsets.last!, seed: 1_400) { $0 % 1_400 < 60 }
    // Little evidence per overlap: exact with the expected delta, and never wrong without it.
    let sparseScene = ScrollFixtureScene(page: sparsePage, frameHeight: 1_800)
    let sparse = runScrollScene(sparseScene, offsets: sparseOffsets, hinted: true)
    check(scrollResultsAppendedExactly(sparse.results, offsets: sparseOffsets, "sparse"), "#95 sparse page stitches every frame at its scroll delta")
    let sparseUnhinted = runScrollScene(sparseScene, offsets: sparseOffsets)
    check(scrollResultsNeverMisglue(sparseUnhinted.results, offsets: sparseOffsets, "sparse, no hint"), "#95 sparse page without a hint never glues at a wrong delta")
    check(sparse.stitcher.stickyFooterRows == 0, "#95 sparse page finds no false sticky footer (got \(String(describing: sparse.stitcher.stickyFooterRows)))")
    check(
        sparse.stitcher.result().map(scrollFixtureRGBA) == scrollPageTopRGBA(sparsePage, rows: sparsePage.height),
        "#95 sparse page is pixel-exact"
    )

    // 450 px top whitespace with a 12 px first scroll, then 600 px scrolls.
    let whitespacePage = makeScrollFixturePage(width: 1_440, height: 4_000, seed: 450) { $0 >= 450 }
    let whitespaceOffsets = [0, 12, 612, 1_212, 1_812, 2_412, 3_012, 3_100]
    let whitespace = runScrollScene(ScrollFixtureScene(page: whitespacePage, frameHeight: 900), offsets: whitespaceOffsets)
    check(scrollResultsAppendedExactly(whitespace.results, offsets: whitespaceOffsets, "top whitespace"), "#95 top whitespace and a 12 px first scroll lock no false header")
    check(
        whitespace.stitcher.result().map(scrollFixtureRGBA) == scrollPageTopRGBA(whitespacePage, rows: whitespacePage.height),
        "#95 top whitespace page is pixel-exact"
    )
}

/// Things fixed on screen that change between frames don't break matching, and the capture recovers.
private func testScrollStitcherChangingOverlaysIssue95() {
    let width = 1_440
    let page = makeScrollFixturePage(width: width, height: 5_000, seed: 900)
    let offsets = scrollFixtureOffsets(deltas: [300, 455, 210, 380], pageHeight: 5_000, contentHeight: 900)
    let bar = makeScrollFixtureBar(width: width, height: 60, hue: 0.45)

    var scrollbarScene = ScrollFixtureScene(page: page, frameHeight: 900)
    scrollbarScene.scrollbar = true
    let scrollbar = runScrollScene(scrollbarScene, offsets: offsets)
    check(scrollResultsAppendedExactly(scrollbar.results, offsets: offsets, "scrollbar"), "#95 overlay scrollbar thumb doesn't break matching")
    check(scrollbar.stitcher.stitchedHeight == 900 + offsets.last!, "#95 overlay scrollbar capture has the full height")

    var translucentScene = ScrollFixtureScene(page: page, frameHeight: 900)
    translucentScene.overlayHeader = bar
    translucentScene.overlayAlpha = 0.85
    let translucent = runScrollScene(translucentScene, offsets: offsets)
    check(scrollResultsAppendedExactly(translucent.results, offsets: offsets, "translucent header"), "#95 translucent sticky header doesn't break matching")

    var appearingScene = ScrollFixtureScene(page: page, frameHeight: 900)
    appearingScene.overlayHeader = bar
    appearingScene.overlayFromOffset = 1_000
    let appearing = runScrollScene(appearingScene, offsets: offsets)
    check(scrollResultsAppendedExactly(appearing.results, offsets: offsets, "appearing header"), "#95 sticky bar appearing mid-capture doesn't break matching")
    check(appearing.stitcher.stitchedHeight == 900 + offsets.last!, "#95 appearing bar capture has the full height")

    var caretScene = ScrollFixtureScene(page: page, frameHeight: 900)
    caretScene.caret = (x: 300, pageY: 1_200, height: 36)
    let caret = runScrollScene(caretScene, offsets: offsets, blinkCaret: true)
    check(scrollResultsAppendedExactly(caret.results, offsets: offsets, "caret"), "#95 blinking caret doesn't break matching")

    var floatScene = ScrollFixtureScene(page: page, frameHeight: 900)
    floatScene.float16 = true
    let float16 = runScrollScene(floatScene, offsets: offsets)
    check(scrollResultsAppendedExactly(float16.results, offsets: offsets, "float16"), "#95 float16 extended-range frames stitch")
    check(float16.stitcher.result()?.height == 900 + offsets.last!, "#95 float16 capture has the full height")

    // A frame with a transient change (unrelated content flashes in) is flagged, then the capture recovers.
    var transient = ScrollStitcher()
    let plain = ScrollFixtureScene(page: page, frameHeight: 900)
    _ = transient.append(frame: plain.frame(at: 0))
    _ = transient.append(frame: plain.frame(at: 300))
    let flashed = makeScrollFixturePage(width: width, height: 900, seed: 77)
    check(transient.append(frame: flashed) == .noOverlap, "#95 transient unrelated frame is flagged")
    check(transient.append(frame: plain.frame(at: 600)) == .appended(newRows: 300), "#95 capture recovers after a transient frame")

    // A half-pixel scroll (two positions blended) may fail on its own, but the next frame lines up again.
    var halfPixel = ScrollStitcher()
    _ = halfPixel.append(frame: plain.frame(at: 0))
    let blendContext = scrollFixtureContext(width: width, height: 900)
    blendContext.draw(plain.frame(at: 300), in: CGRect(x: 0, y: 0, width: width, height: 900))
    blendContext.setBlendMode(.normal)
    blendContext.setAlpha(0.5)
    blendContext.draw(plain.frame(at: 301), in: CGRect(x: 0, y: 0, width: width, height: 900))
    let halfResult = halfPixel.append(frame: blendContext.makeImage()!)
    check(halfPixel.append(frame: plain.frame(at: 600)) != .noOverlap, "#95 capture recovers after a half-pixel frame (half-pixel frame: \(halfResult))")
    check(halfPixel.stitchedHeight == 900 + 600, "#95 half-pixel frame leaves the full height (\(halfPixel.stitchedHeight))")
}

/// CoreText lists, chat and code at 2880×1800: exact deltas when scrolling, never a glue or a
/// "no scroll" after a jump past the overlap.
private func testScrollStitcherRealisticPagesIssue95() {
    let list = makeScrollFixtureTextPage(width: 2_880, height: 10_800, scale: 2, kind: .list, seed: 99)
    let listScene = ScrollFixtureScene(page: list, frameHeight: 1_800)
    let wheel = Array(scrollFixtureOffsets(deltas: [120, 160, 80, 200], pageHeight: 10_800, contentHeight: 1_800).prefix(36))
    let wheelRun = runScrollScene(listScene, offsets: wheel)
    check(scrollResultsAppendedExactly(wheelRun.results, offsets: wheel, "list wheel"), "#95 realistic list stitches every wheel step exactly")
    let trackpad = Array(scrollFixtureOffsets(deltas: [6, 14, 24, 2, 50, 80, 16], pageHeight: 10_800, contentHeight: 1_800).prefix(40))
    let trackpadRun = runScrollScene(listScene, offsets: trackpad)
    check(scrollResultsAppendedExactly(trackpadRun.results, offsets: trackpad, "list trackpad"), "#95 realistic list stitches small trackpad steps exactly")

    let shortLabel = makeScrollFixtureTextPage(width: 1_440, height: 6_000, scale: 1, kind: .shortLabelList, seed: 4)
    let shortOffsets = scrollFixtureOffsets(deltas: [150, 227, 105, 305], pageHeight: 6_000, contentHeight: 900)
    let shortRun = runScrollScene(ScrollFixtureScene(page: shortLabel, frameHeight: 900), offsets: shortOffsets)
    check(scrollResultsAppendedExactly(shortRun.results, offsets: shortOffsets, "short labels"), "#95 list rows differing only in a time label stitch exactly")

    let chat = makeScrollFixtureTextPage(width: 2_000, height: 14_400, scale: 2, kind: .chat, seed: 99)
    let code = makeScrollFixtureTextPage(width: 2_880, height: 14_400, scale: 2, kind: .code, seed: 99)
    var jumpsGlued: [String] = []
    for (name, page) in [("list", list), ("chat", chat), ("code", code)] {
        let scene = ScrollFixtureScene(page: page, frameHeight: 1_800)
        for (start, jump) in [(600, 1_837), (3_600, 3_611), (4_800, 1_837), (6_600, 3_611)] where start + jump + 1_800 <= page.height {
            var stitcher = ScrollStitcher()
            _ = stitcher.append(frame: scene.frame(at: start))
            let result = stitcher.append(frame: scene.frame(at: start + jump))
            if result != .noOverlap, result != .ambiguousOverlap {
                jumpsGlued.append("\(name) \(start)->\(start + jump): \(result)")
            }
        }
    }
    check(jumpsGlued.isEmpty, "#95 jumps past the overlap are never glued or skipped (\(jumpsGlued))")

    var differentDocs: [String] = []
    for kind in [ScrollFixtureTextKind.code, .list] {
        var stitcher = ScrollStitcher()
        _ = stitcher.append(frame: makeScrollFixtureTextPage(width: 2_880, height: 1_800, scale: 2, kind: kind, seed: 1))
        let result = stitcher.append(frame: makeScrollFixtureTextPage(width: 2_880, height: 1_800, scale: 2, kind: kind, seed: 2))
        if result != .noOverlap, result != .ambiguousOverlap { differentDocs.append("\(kind): \(result)") }
    }
    check(differentDocs.isEmpty, "#95 two different documents with the same layout are never glued or skipped (\(differentDocs))")

    // A text block scrolling into view from a blank stretch can't be placed: ambiguous, not "no overlap".
    let entering = makeScrollFixturePage(width: 1_440, height: 3_000, seed: 31) { $0 >= 1_600 }
    var enteringStitcher = ScrollStitcher()
    let enteringScene = ScrollFixtureScene(page: entering, frameHeight: 900)
    _ = enteringStitcher.append(frame: enteringScene.frame(at: 0))
    check(enteringStitcher.append(frame: enteringScene.frame(at: 300)) == .ambiguousOverlap, "#95 blank overlap with a block entering view is ambiguous")
    check(enteringStitcher.append(frame: enteringScene.frame(at: 1_000)) == .ambiguousOverlap, "#95 blank overlap with a block further in view is ambiguous")
    check(enteringStitcher.consecutiveMisses == 2, "#95 consecutive misses are counted (\(enteringStitcher.consecutiveMisses))")
}

/// A stalled capture continues from a newer frame through `reanchor`, with the gap reported.
private func testScrollStitcherReanchorIssue95() {
    let width = 1_440
    let page = makeScrollFixturePage(width: width, height: 6_000, seed: 455)
    let header = makeScrollFixtureBar(width: width, height: 50, hue: 0.9)
    let footer = makeScrollFixtureBar(width: width, height: 30, hue: 0.6)
    let scene = ScrollFixtureScene(page: page, frameHeight: 900, header: header, footer: footer)
    var stitcher = ScrollStitcher()
    _ = stitcher.append(frame: scene.frame(at: 0))
    _ = stitcher.append(frame: scene.frame(at: 300))
    // A fast flick past the overlap stalls matching.
    let stalled = [2_100, 2_400, 2_700].map { stitcher.append(frame: scene.frame(at: $0)) }
    check(stalled.allSatisfy { $0 == .noOverlap }, "#95 frames after a flick report no overlap (\(stalled))")
    check(stitcher.consecutiveMisses == 3, "#95 three misses counted before reanchoring")
    let heightBefore = stitcher.stitchedHeight
    let reanchored = stitcher.reanchor(frame: scene.frame(at: 2_700))
    let gapY = heightBefore - footer.height
    check(stitcher.gaps == [gapY], "#95 reanchor reports the gap at y \(gapY) (got \(stitcher.gaps))")
    check(reanchored == .appended(newRows: 900 - header.height - footer.height), "#95 reanchor adds the frame below the sticky header (\(reanchored))")
    check(stitcher.consecutiveMisses == 0, "#95 reanchor resets the miss count")
    let after = [3_000, 3_380, 3_590].map { stitcher.append(frame: scene.frame(at: $0)) }
    check(after == [.appended(newRows: 300), .appended(newRows: 380), .appended(newRows: 210)], "#95 frames after reanchor stitch at their deltas (\(after))")
    check(stitcher.stitchedHeight == gapY + 900 - header.height + 890, "#95 height after reanchor adds up (\(stitcher.stitchedHeight))")
    // The rows right after the gap are the reanchored frame's content.
    if let image = stitcher.result() {
        let rows = image.cropping(to: CGRect(x: 0, y: gapY, width: width, height: 100))!
        let expected = page.cropping(to: CGRect(x: 0, y: 2_700, width: width, height: 100))!
        check(scrollFixtureRGBA(rows) == scrollFixtureRGBA(expected), "#95 content after the gap comes from the reanchored frame")
    } else {
        check(false, "#95 result after reanchor")
    }
}

/// Settings pages, bars appearing mid-capture, reanchor edge cases and appending after `result()`.
private func testScrollStitcherRound3Issue95() {
    // Settings page (short labels, toggles, separators): a jump whose only fitting rows are toggles and
    // separators must not glue (seed 11 used to glue +1457 for a true +1837).
    for dark in [false, true] {
        let settings = makeScrollFixtureSettingsPage(width: 2_880, height: 14_400, scale: 2, dark: dark, seed: 11)
        let scene = ScrollFixtureScene(page: settings, frameHeight: 1_800)
        var glued: [String] = []
        for (start, jump) in [(5_500, 1_837), (1_000, 1_600), (3_000, 1_837), (8_000, 3_611)] {
            var stitcher = ScrollStitcher()
            _ = stitcher.append(frame: scene.frame(at: start))
            let result = stitcher.append(frame: scene.frame(at: start + jump))
            if result != .noOverlap, result != .ambiguousOverlap { glued.append("\(start)->\(start + jump): \(result)") }
        }
        check(glued.isEmpty, "#95 settings page (dark \(dark)) jumps are never glued (\(glued))")
        let wheel = Array(scrollFixtureOffsets(deltas: [120, 160, 80, 200], pageHeight: 14_400, contentHeight: 1_800).prefix(24))
        let run = runScrollScene(scene, offsets: wheel)
        check(scrollResultsAppendedExactly(run.results, offsets: wheel, "settings wheel"), "#95 settings page (dark \(dark)) stitches wheel steps exactly")
    }

    // A sticky bar appearing under a fixed header becomes part of the sticky header.
    let page = makeScrollFixturePage(width: 1_440, height: 6_000, seed: 901)
    let topBar = makeScrollFixtureBar(width: 1_440, height: 50, hue: 0.9)
    var subNav = ScrollFixtureScene(page: page, frameHeight: 900, header: topBar)
    subNav.overlayHeader = makeScrollFixtureBar(width: 1_440, height: 100, hue: 0.1)
    subNav.overlayFromOffset = 1_000
    let subNavOffsets = scrollFixtureOffsets(deltas: [455], pageHeight: 6_000, contentHeight: 850)
    let subNavRun = runScrollScene(subNav, offsets: subNavOffsets)
    check(scrollResultsAppendedExactly(subNavRun.results, offsets: subNavOffsets, "sub-nav"), "#95 100 px bar appearing under a header at 455 px steps stitches exactly")
    check(subNavRun.stitcher.stickyHeaderRows == 150, "#95 appeared bar joins the sticky header (\(String(describing: subNavRun.stitcher.stickyHeaderRows)))")
    // A taller bar can push a big step past what's left visible: no wrong glue, and reanchor recovers.
    var tall = subNav
    tall.overlayHeader = makeScrollFixtureBar(width: 1_440, height: 140, hue: 0.1)
    tall.overlayFromOffset = 700
    let tallOffsets = [0, 300, 755, 965, 1_345, 1_382, 1_992, 2_292, 2_747]
    let tallRun = runScrollScene(tall, offsets: tallOffsets)
    check(scrollResultsNeverMisglue(tallRun.results, offsets: tallOffsets, "tall bar"), "#95 140 px bar appearing never glues at a wrong delta")
    var tallStitcher = tallRun.stitcher
    if tallStitcher.consecutiveMisses > 0 {
        _ = tallStitcher.reanchor(frame: tall.frame(at: 2_747))
        check(tallStitcher.append(frame: tall.frame(at: 3_000)) == .appended(newRows: 253), "#95 capture continues after reanchoring past a tall bar")
    }

    // reanchor edge cases.
    let header = makeScrollFixtureBar(width: 1_440, height: 60, hue: 0.2)
    let footer = makeScrollFixtureBar(width: 1_440, height: 40, hue: 0.8)
    let barred = ScrollFixtureScene(page: page, frameHeight: 900, header: header, footer: footer)
    var twice = ScrollStitcher()
    _ = twice.append(frame: barred.frame(at: 0))
    _ = twice.append(frame: barred.frame(at: 300))
    check(twice.reanchor(frame: barred.frame(at: 3_000)) == .appended(newRows: 800), "#95 reanchor after a jump joins the frame without its sticky bars")
    check(twice.reanchor(frame: barred.frame(at: 3_000)) == .skippedNoScroll, "#95 reanchor twice on the same frame adds nothing")
    check(twice.gaps.count == 1, "#95 reanchor twice records one gap (\(twice.gaps))")
    var unchanged = ScrollStitcher()
    _ = unchanged.append(frame: barred.frame(at: 0))
    _ = unchanged.append(frame: barred.frame(at: 300))
    check(unchanged.reanchor(frame: barred.frame(at: 300)) == .skippedNoScroll && unchanged.gaps.isEmpty, "#95 reanchor on an unchanged frame adds nothing and no gap")
    check(unchanged.reanchor(frame: barred.frame(at: 500)) == .appended(newRows: 200) && unchanged.gaps.isEmpty, "#95 reanchor on an overlapping frame just appends")
    var early = ScrollStitcher()
    _ = early.append(frame: barred.frame(at: 0))
    _ = early.reanchor(frame: barred.frame(at: 3_000))
    _ = early.append(frame: barred.frame(at: 3_250))
    // Before any pair, no sticky rows are known: rows that merely look unchanged could be repeating
    // content, so the frame is joined whole (bars show again at the gap) and nothing is cut.
    if let image = early.result(), let gap = early.gaps.first {
        let afterGap = scrollFixtureRGBA(image.cropping(to: CGRect(x: 0, y: gap + 60, width: 1_440, height: 200))!)
        let expected = scrollFixtureRGBA(page.cropping(to: CGRect(x: 0, y: 3_000, width: 1_440, height: 200))!)
        let bottom = scrollFixtureRGBA(image.cropping(to: CGRect(x: 0, y: image.height - 40, width: 1_440, height: 40))!)
        check(gap == 900 && afterGap == expected, "#95 reanchor right after the first frame joins it whole below the first (gap \(gap))")
        check(bottom == scrollFixtureRGBA(footer) && image.height == 900 + 900 + 250, "#95 reanchor right after the first frame cuts no content (\(image.height))")
        check(early.stickyHeaderRows == 60 && early.stickyFooterRows == 40, "#95 sticky bars are known again after the next pair")
    } else {
        check(false, "#95 reanchor right after the first frame records a gap")
    }

    // Appending after result(): the image keeps its pixels and the strip makes one copy into its reservation.
    var shared = ScrollStitcher()
    _ = shared.append(frame: barred.frame(at: 0))
    _ = shared.append(frame: barred.frame(at: 300))
    let reservation = shared.stripCapacityBytes
    if let snapshot = shared.result() {
        let pixels = scrollFixtureRGBA(snapshot)
        _ = shared.append(frame: barred.frame(at: 600))
        check(scrollFixtureRGBA(snapshot) == pixels, "#95 image from result() is unchanged by later appends")
        check(shared.stripCapacityBytes == reservation, "#95 append after result() keeps the reservation instead of doubling (\(shared.stripCapacityBytes) vs \(reservation))")
    }
}

/// Repeating pages (forms, calendars, short-reply chat, photo grids), where a delta one block off fits
/// almost as well as the true one; hover highlights; and the expected-delta window.
/// Chrome floating over the content: translucent headers over smooth gradients, a floating button,
/// a fixed sidebar holding text (1000×640 at 1x).
private func testScrollStitcherFloatingChromeIssue95() {
    func scene(_ kind: ScrollFixtureChromeKind, seed: UInt64 = 11) -> ScrollFixtureScene {
        var scene = ScrollFixtureScene(page: makeScrollFixtureChromePage(kind, width: 1_000, height: 7_000, seed: seed), frameHeight: 640)
        scene.fixedOverlay = makeScrollFixtureChromeOverlay(kind, width: 1_000, frameHeight: 640)
        return scene
    }
    /// Warm-up `p0 -> p1` (hinted), then `p1 -> p2`; returns the second result and the stitcher.
    func pair(
        _ scene: ScrollFixtureScene, _ p0: Int, _ p1: Int, _ p2: Int, window: ClosedRange<Int>?, warmUp: ((ScrollStitchAppendResult) -> Void)? = nil
    ) -> (ScrollStitchAppendResult, ScrollStitcher) {
        var stitcher = ScrollStitcher()
        _ = stitcher.append(frame: scene.frame(at: p0))
        let warm = stitcher.append(frame: scene.frame(at: p1), expectedDelta: scrollFixtureHint(p1 - p0))
        if let warmUp { warmUp(warm) } else { check(warm == .appended(newRows: p1 - p0), "#95 warm-up \(p0)->\(p1) appends exactly (\(warm))") }
        guard warm == .appended(newRows: p1 - p0) else { return (warm, stitcher) }
        return (stitcher.append(frame: scene.frame(at: p2), expectedDelta: window), stitcher)
    }
    func isMiss(_ result: ScrollStitchAppendResult) -> Bool { result == .noOverlap || result == .ambiguousOverlap }

    // B1: past the sticky-skipping search's last delta (592 content rows - 80), the clamped edge (512)
    // used to win. Never glue it; inside reach the true delta still wins.
    let photos = scene(.photoGrid)
    for delta in [512, 513, 514, 516, 530] {
        for window in [scrollFixtureHint(delta), nil] {
            let (result, _) = pair(photos, 3_500, 3_800, 3_800 + delta, window: window)
            check(isMiss(result) || result == .appended(newRows: delta), "#95 photo grid t=\(delta) window \(String(describing: window)) is never glued at the clamped edge (\(result))")
        }
    }
    for delta in [505, 510] {
        let (result, _) = pair(photos, 3_500, 3_800, 3_800 + delta, window: scrollFixtureHint(delta))
        check(result == .appended(newRows: delta), "#95 photo grid t=\(delta) near the edge appends exactly (\(result))")
    }

    // B2: dark feed, translucent header plus a floating button over gradient images: a smooth neighbor
    // used to win mid-window.
    for (seed, p0, warm, delta) in [(UInt64(12), 5_456, 377, 477), (13, 299, 294, 491)] {
        let feed = scene(.darkFeed, seed: seed)
        let (result, _) = pair(feed, p0, p0 + warm, p0 + warm + delta, window: scrollFixtureHint(delta))
        check(isMiss(result) || result == .appended(newRows: delta), "#95 dark feed seed \(seed) t=\(delta) is never glued off by a few rows (\(result))")
    }
    let feed = scene(.darkFeed)
    let (feedResult, _) = pair(feed, 1_078, 1_403, 1_847, window: 378...510)
    check(feedResult == .appended(newRows: 444), "#95 dark feed under a floating button appends exactly (\(feedResult))")

    // B3: a fixed sidebar of links: its rows stay put and must neither block the match nor count as header.
    let docs = scene(.docsSidebar)
    for window in [128...172, nil] as [ClosedRange<Int>?] {
        let (result, stitcher) = pair(docs, 800, 1_000, 1_150, window: window)
        check(result == .appended(newRows: 150), "#95 docs beside a fixed sidebar appends exactly, window \(String(describing: window)) (\(result))")
        check(stitcher.stickyHeaderRows == 52, "#95 docs sticky header is the 52 px top bar, not the sidebar (\(String(describing: stitcher.stickyHeaderRows)))")
    }

    // Random pairs on all three pages: never wrong; hinted, nearly always exact. A first pair over a
    // picture whose rows are all alike (a left-to-right gradient) may rightly stay ambiguous.
    var rng = ScrollFixtureRandom(state: 42)
    for kind in [ScrollFixtureChromeKind.photoGrid, .darkFeed, .docsSidebar] {
        let page = scene(kind)
        var wrong: [String] = []
        var hintedMisses = 0
        for _ in 0..<40 {
            let warm = Int.random(in: 120...380, using: &rng), delta = Int.random(in: 64...480, using: &rng)
            let p0 = Int.random(in: 0...(7_000 - 640 - warm - delta - 1), using: &rng)
            for hinted in [true, false] {
                var warmMissed = false
                let (result, _) = pair(page, p0, p0 + warm, p0 + warm + delta, window: hinted ? scrollFixtureHint(delta) : nil) { warmResult in
                    if case .appended(let rows) = warmResult, rows != warm { wrong.append("warm-up \(p0)+\(warm) got \(rows)") }
                    warmMissed = isMiss(warmResult)
                }
                if warmMissed {
                    if hinted { hintedMisses += 1 }
                    continue
                }
                if case .appended(let rows) = result, rows != delta { wrong.append("\(p0)+\(warm)+\(delta) hinted=\(hinted) got \(rows)") }
                if hinted, isMiss(result) { hintedMisses += 1 }
            }
        }
        check(wrong.isEmpty, "#95 \(kind) random pairs are never glued wrong \(wrong)")
        check(hintedMisses <= 2, "#95 \(kind) hinted appends miss at most 2 in 80 (\(hintedMisses))")
    }
}

private func testScrollStitcherRepeatingPagesIssue95() {
    func isMiss(_ result: ScrollStitchAppendResult) -> Bool {
        result == .noOverlap || result == .ambiguousOverlap
    }
    func pair(_ scene: ScrollFixtureScene, _ from: Int, _ to: Int, hinted: Bool) -> ScrollStitchAppendResult {
        var stitcher = ScrollStitcher()
        _ = stitcher.append(frame: scene.frame(at: from))
        return stitcher.append(frame: scene.frame(at: to), expectedDelta: hinted ? scrollFixtureHint(to - from) : nil)
    }

    // Jumps past the overlap that used to glue one block off, with and without a hint.
    let big = (width: 2_880, height: 1_800, pageHeight: 14_400, seed: UInt64(2_891))
    let calendar = ScrollFixtureScene(page: makeScrollFixtureRepeatPage(.calendar, width: big.width, height: big.pageHeight, scale: 2, seed: big.seed), frameHeight: big.height)
    let chat = ScrollFixtureScene(page: makeScrollFixtureRepeatPage(.chat, width: big.width, height: big.pageHeight, scale: 2, seed: big.seed), frameHeight: big.height)
    let form = ScrollFixtureScene(page: makeScrollFixtureRepeatPage(.form(fieldsPerSection: 5), width: big.width, height: big.pageHeight, scale: 2, seed: big.seed), frameHeight: big.height)
    var photos = ScrollFixtureScene(page: makeScrollFixtureRepeatPage(.photos, width: 1_440, height: 7_200, scale: 1, seed: 23), frameHeight: 900)
    photos.header = makeScrollFixtureBar(width: 1_440, height: 120, hue: 0.55)
    let jumps: [(String, ScrollFixtureScene, Int, Int)] = [
        ("calendar, a month lost", calendar, 0, 2_705), ("chat with short replies", chat, 5_661, 7_498),
        ("form one section off", form, 0, 1_600), ("form two sections off", form, 0, 2_705),
        ("photo grid under a header", photos, 2_664, 3_449),
    ]
    for (name, scene, from, to) in jumps {
        let unhinted = pair(scene, from, to, hinted: false)
        let hinted = pair(scene, from, to, hinted: true)
        check(isMiss(unhinted) && isMiss(hinted), "#95 \(name) jump \(from)->\(to) is never glued (\(unhinted), with hint \(hinted))")
    }

    // Ordinary scrolling: exact with the expected delta, never wrong without it.
    let small = (width: 1_440, height: 900, pageHeight: 6_300)
    func page(_ kind: ScrollFixtureRepeatKind, seed: UInt64 = 7) -> CGImage {
        makeScrollFixtureRepeatPage(kind, width: small.width, height: small.pageHeight, scale: 1, seed: seed)
    }
    var hover = ScrollFixtureScene(page: page(.chat), frameHeight: small.height)
    hover.hoverScreenY = small.height * 55 / 100
    hover.hoverRowHeight = 56
    var progress = ScrollFixtureScene(page: page(.chat), frameHeight: small.height)
    progress.progressScreenY = small.height / 2
    let scrolls: [(String, ScrollFixtureScene, [Int])] = [
        ("form, 5 fields, 468 px steps", ScrollFixtureScene(page: page(.form(fieldsPerSection: 5)), frameHeight: small.height), [468]),
        ("titled form, 3 fields, 40% steps", ScrollFixtureScene(page: page(.titledForm(fieldsPerSection: 3)), frameHeight: small.height), [360]),
        ("calendar, big steps", ScrollFixtureScene(page: page(.calendar), frameHeight: small.height), [405, 270, 540]),
        ("timeline, big steps", ScrollFixtureScene(page: page(.timeline), frameHeight: small.height), [405, 540]),
        ("photo grid, wheel", ScrollFixtureScene(page: page(.photos), frameHeight: small.height), [60, 80, 40, 100]),
        ("chat with a hover highlight", hover, [180, 315, 450, 80]),
        ("chat with a mid-screen progress bar", progress, [180, 315, 450, 80]),
    ]
    for (name, scene, deltas) in scrolls {
        let offsets = Array(scrollFixtureOffsets(deltas: deltas, pageHeight: small.pageHeight, contentHeight: small.height).prefix(14))
        let hinted = runScrollScene(scene, offsets: offsets, hinted: true)
        check(scrollResultsAppendedExactly(hinted.results, offsets: offsets, name), "#95 \(name): exact with the expected delta")
        let unhinted = runScrollScene(scene, offsets: offsets)
        check(scrollResultsNeverMisglue(unhinted.results, offsets: offsets, name), "#95 \(name): never wrong without it")
    }

    // A delta outside the window is never accepted, even when it fits perfectly.
    let prose = ScrollFixtureScene(page: makeScrollFixturePage(width: 1_440, height: 4_000, seed: 31), frameHeight: 900)
    var windowed = ScrollStitcher()
    _ = windowed.append(frame: prose.frame(at: 0))
    let outside = windowed.append(frame: prose.frame(at: 300), expectedDelta: 400...500)
    check(isMiss(outside), "#95 a fitting delta outside the expected window is rejected (\(outside))")
    check(windowed.append(frame: prose.frame(at: 300), expectedDelta: 250...350) == .appended(newRows: 300), "#95 the same frame is stitched once the window holds its delta")
}

/// 30 frames of 1440×900 @2x (2880×1800). This harness builds unoptimized, so the 1 s target from the
/// issue is checked by the -O run in run-recording-core-tests.sh; here it is a loose regression guard.
private func testScrollStitcherPerformanceIssue95() {
    for sparse in [false, true] {
        let label = sparse ? "sparse" : "dense"
        let timing = measureScrollStitch30Frames(sparse: sparse)
        print("  #95 -Onone \(label): 30 frames 2880x1800 -> \(timing.stitchedHeight) px in \(String(format: "%.3f", timing.seconds)) s")
        check(timing.appendedAll, "#95 all 30 \(label) performance frames appended")
        check(timing.stitchedHeight == timing.expectedHeight, "#95 \(label) performance stitch height matches the page")
        check(timing.seconds < 3.0, "#95 \(label) 30-frame stitch under 3 s unoptimized (took \(timing.seconds) s)")
    }
}

// MARK: - Issue #97 Export Presets Engine (preset resolver, README GIF size fit, custom store, reframing)

private func issue97CameraContains(_ rect: CameraRect, _ point: ZoomFocusPoint, tolerance: Double = 1e-9) -> Bool {
    point.x >= rect.x - tolerance && point.x <= rect.x + rect.width + tolerance
        && point.y >= rect.y - tolerance && point.y <= rect.y + rect.height + tolerance
}

private func issue97CameraInsideUnit(_ rect: CameraRect, tolerance: Double = 1e-9) -> Bool {
    rect.x >= -tolerance && rect.y >= -tolerance
        && rect.x + rect.width <= 1.0 + tolerance && rect.y + rect.height <= 1.0 + tolerance
        && rect.width > 0 && rect.height > 0
}

private func issue97PixelAspect(_ rect: CameraRect, sourceSize: CGSize) -> Double {
    (rect.width * Double(sourceSize.width)) / max(1e-9, rect.height * Double(sourceSize.height))
}

private func issue97CameraWithin(_ inner: CameraRect, _ outer: CameraRect, tolerance: Double = 1e-9) -> Bool {
    inner.x >= outer.x - tolerance && inner.y >= outer.y - tolerance
        && inner.x + inner.width <= outer.x + outer.width + tolerance
        && inner.y + inner.height <= outer.y + outer.height + tolerance
}

private let issue97SweepSources: [CGSize] = [
    CGSize(width: 1920, height: 1080),
    CGSize(width: 2880, height: 1800),
    CGSize(width: 3440, height: 1440),
    CGSize(width: 5120, height: 1440),
    CGSize(width: 1080, height: 1920),
    CGSize(width: 1441, height: 901),
]

private func testReframeGeometryIssue97() {
    print("Test: Issue #97 — aspect reframing geometry")

    let edgeFocuses: [(String, ZoomFocusPoint)] = [
        ("left", ZoomFocusPoint(x: 0.02, y: 0.5)),
        ("right", ZoomFocusPoint(x: 0.98, y: 0.5)),
        ("top", ZoomFocusPoint(x: 0.5, y: 0.02)),
        ("bottom", ZoomFocusPoint(x: 0.5, y: 0.98)),
        ("top-left", ZoomFocusPoint(x: 0.0, y: 0.0)),
        ("bottom-right", ZoomFocusPoint(x: 1.0, y: 1.0)),
    ]

    for source in issue97SweepSources {
        for aspect in RecordingExportAspect.allCases {
            let label = "\(Int(source.width))×\(Int(source.height)) \(aspect.title)"

            // No zoom: centre crop of the full frame at the exact target aspect.
            let centre = RecordingReframeGeometry.cropRect(sourceSize: source, aspect: aspect, focus: nil)
            check(issue97CameraInsideUnit(centre), "#97 \(label): centre crop stays inside source")
            check(abs(centre.center.x - 0.5) < 1e-9 && abs(centre.center.y - 0.5) < 1e-9, "#97 \(label): no focus falls back to centre")
            check(abs(issue97PixelAspect(centre, sourceSize: source) - aspect.ratio) < 1e-6, "#97 \(label): crop has target aspect")
            check(abs(max(centre.width, centre.height) - 1.0) < 1e-9, "#97 \(label): crop is the largest that fits")

            // No zoom plan at all: the reframe timeline keeps the centre crop for the whole clip.
            let idle = RecordingReframeTimeline(duration: 2.0, segments: [], cameraTimeline: nil, sourceSize: source, aspect: aspect)
            let idleCrops = stride(from: 0.0, through: 2.0, by: 0.25).map {
                idle.cropRect(camera: .fullFrame, at: $0, sourceSize: source, aspect: aspect)
            }
            check(idleCrops.allSatisfy { $0 == centre }, "#97 \(label): no zoom keeps the centre crop")

            for (edge, focus) in edgeFocuses {
                let crop = RecordingReframeGeometry.cropRect(sourceSize: source, aspect: aspect, focus: focus)
                check(issue97CameraContains(crop, focus), "#97 \(label): focus near \(edge) stays inside crop")
                check(issue97CameraInsideUnit(crop), "#97 \(label): crop for \(edge) focus never leaves source")
            }

            // Even, downscale-only output sizes for every resolution.
            for resolution in RecordingExportResolution.allCases {
                var config = RecordingExportConfig.default
                config.resolution = resolution
                config.aspect = aspect
                let out = config.resolvedOutputSize(for: source)
                let w = Int(out.width), h = Int(out.height)
                check(w % 2 == 0 && h % 2 == 0, "#97 \(label) \(resolution.title): output \(w)×\(h) is even")
                check(out.width <= source.width && out.height <= source.height, "#97 \(label) \(resolution.title): output never upscales")
                check(abs(Double(w) / Double(h) - aspect.ratio) < 0.01, "#97 \(label) \(resolution.title): output keeps the aspect (\(w)×\(h))")
            }
        }
    }

    // Degenerate inputs stay finite and in bounds.
    let weird = RecordingReframeGeometry.cropRect(
        sourceSize: CGSize(width: 0, height: CGFloat.nan),
        aspect: .square1x1,
        focus: ZoomFocusPoint(x: .infinity, y: -4),
        within: CameraRect(x: -1, y: 2, width: 5, height: Double.nan),
        keeping: ZoomFocusPoint(x: Double.nan, y: 9)
    )
    check(issue97CameraInsideUnit(weird) && weird.x.isFinite && weird.y.isFinite, "#97: degenerate reframe input stays finite and in bounds")

    // Output sizes for reframed configs.
    var square = RecordingExportConfig.default
    square.resolution = .p1080
    square.aspect = .square1x1
    check(square.resolvedOutputSize(for: CGSize(width: 1920, height: 1200)) == CGSize(width: 1080, height: 1080), "#97: 1:1 1080p of 1920×1200 is 1080×1080")
    var wide = square
    wide.aspect = .wide16x9
    check(wide.resolvedOutputSize(for: CGSize(width: 2640, height: 1160)) == CGSize(width: 1920, height: 1080), "#97: 16:9 1080p of 2640×1160 is 1920×1080")
    check(wide.resolvedOutputSize(for: CGSize(width: 1280, height: 720)) == CGSize(width: 1280, height: 720), "#97: 16:9 1080p never upscales")
}

/// Sweep: zoom 1.1–4×, focus over a 101×11 and an 11×101 grid (edges and mid-range), every source
/// shape. The camera is the zoom plan's clamped viewport; the eased crop centre is deliberately set
/// to bad values (camera centre, mirrored focus) to prove the exact-focus clamp alone keeps it in frame.
private func testReframeFocusSweepIssue97() {
    print("Test: Issue #97 — reframe focus sweep (zoom 1.1–4×, focus grid, portrait/ultrawide/odd sources)")
    let zooms = [1.1, 1.4, 1.7, 2.0, 2.5, 3.0, 3.5, 4.0]
    var grid: [ZoomFocusPoint] = []
    for i in 0...100 { for j in 0...10 { grid.append(ZoomFocusPoint(x: Double(i) / 100, y: Double(j) / 10)) } }
    for i in 0...10 { for j in 0...100 { grid.append(ZoomFocusPoint(x: Double(i) / 10, y: Double(j) / 100)) } }

    for source in issue97SweepSources {
        for aspect in RecordingExportAspect.allCases {
            var total = 0, outside = 0, leavesSource = 0, leavesCamera = 0, wrongAspect = 0
            for zoom in zooms {
                for focus in grid {
                    let camera = CameraRect.clamped(centerX: focus.x, centerY: focus.y, zoom: zoom)
                    for eased in [camera.center, ZoomFocusPoint(x: 1 - focus.x, y: 1 - focus.y), focus] {
                        let crop = RecordingReframeGeometry.cropRect(sourceSize: source, aspect: aspect, focus: eased, within: camera, keeping: focus)
                        total += 1
                        if !issue97CameraContains(crop, focus) { outside += 1 }
                        if !issue97CameraInsideUnit(crop) { leavesSource += 1 }
                        if !issue97CameraWithin(crop, camera) { leavesCamera += 1 }
                        if abs(issue97PixelAspect(crop, sourceSize: source) - aspect.ratio) > 1e-6 { wrongAspect += 1 }
                    }
                }
            }
            let label = "\(Int(source.width))×\(Int(source.height)) \(aspect.title)"
            check(outside == 0, "#97 sweep \(label): focus outside crop \(outside)/\(total)")
            check(leavesSource == 0, "#97 sweep \(label): crop leaves source \(leavesSource)/\(total)")
            check(leavesCamera == 0, "#97 sweep \(label): crop leaves zoom camera \(leavesCamera)/\(total)")
            check(wrongAspect == 0, "#97 sweep \(label): crop aspect off \(wrongAspect)/\(total)")
        }
    }
}

private struct Issue97MotionReport {
    var visibleFrames = 0
    var outsideFrames = 0
    var maxOutsideDistance = 0.0
    var leavesCamera = 0
    var speedViolations = 0
    var maxCropStep = 0.0     // crop-centre motion per sample, in crop widths/heights
    var maxCameraStep = 0.0   // camera-edge motion per sample, same units
}

/// Renders the reframe path the way export does (via `RecordingRenderPlan`) and measures, per 60 Hz
/// sample, focus containment and crop motion against camera motion.
private func issue97MeasureReframeMotion(
    source: CGSize,
    aspect: RecordingExportAspect,
    segments: [ZoomSegment],
    duration: Double,
    autoZoom: Bool = true
) -> Issue97MotionReport {
    var config = RecordingExportConfig.default
    config.autoZoomEnabled = autoZoom
    config.aspect = aspect
    let plan = RecordingRenderPlan.make(eventLog: nil, overrideSegments: segments, sourceSize: source, duration: duration, frameRate: 60, config: config)
    var report = Issue97MotionReport()
    guard let reframe = plan.reframeTimeline else { report.leavesCamera = -1; return report }
    var previous: (crop: CameraRect, camera: CameraRect)?
    for frame in 0...Int(duration * 60) {
        let t = Double(frame) / 60
        let camera = autoZoom ? plan.cameraTimeline.cameraRect(at: t) : .fullFrame
        let crop = reframe.cropRect(camera: camera, at: t, sourceSize: source, aspect: aspect)
        if !issue97CameraWithin(crop, camera) || !issue97CameraInsideUnit(crop) { report.leavesCamera += 1 }
        if let focus = reframe.plannedFocus(at: t), issue97CameraContains(camera, focus) {
            report.visibleFrames += 1
            if !issue97CameraContains(crop, focus) {
                report.outsideFrames += 1
                let dx = max(crop.x - focus.x, focus.x - (crop.x + crop.width), 0)
                let dy = max(crop.y - focus.y, focus.y - (crop.y + crop.height), 0)
                report.maxOutsideDistance = max(report.maxOutsideDistance, max(dx / crop.width, dy / crop.height))
            }
        }
        if let previous {
            let pc = previous.camera
            let camX = abs(camera.x - pc.x) + abs((camera.x + camera.width) - (pc.x + pc.width))
            let camY = abs(camera.y - pc.y) + abs((camera.y + camera.height) - (pc.y + pc.height))
            let stepX = abs(crop.center.x - previous.crop.center.x)
            let stepY = abs(crop.center.y - previous.crop.center.y)
            let eps = RecordingReframeTimeline.maxExtraSpeed
            if stepX > camX + eps * crop.width + 1e-6 || stepY > camY + eps * crop.height + 1e-6 {
                report.speedViolations += 1
            }
            report.maxCropStep = max(report.maxCropStep, stepX / crop.width, stepY / crop.height)
            report.maxCameraStep = max(report.maxCameraStep, camX / crop.width, camY / crop.height)
        }
        previous = (crop, camera)
    }
    return report
}

/// Crop motion scenarios from the PR #101 review (keyframe jumps, rapid typing keyframes,
/// back-to-back segments, portrait/ultrawide, segment at t = 0) plus every sweep source with edge,
/// corner and keyframe segments. No frames are exempt: every 60 Hz step is bounded by camera edge
/// motion + `maxExtraSpeed` crop sizes, and a visible planned focus stays inside the crop.
private func testReframeTimelineIssue97() {
    print("Test: Issue #97 — reframe crop follows the zoom plan focus without jump cuts")
    func kf(_ t: Double, _ x: Double, _ y: Double) -> ZoomFocusKeyframe { ZoomFocusKeyframe(time: t, focus: ZoomFocusPoint(x: x, y: y)) }
    let hd = CGSize(width: 1920, height: 1080)
    var typing: [ZoomFocusKeyframe] = []
    for i in 0..<12 { typing.append(kf(1.0 + Double(i) * 0.25, i % 2 == 0 ? 0.3 : 0.7, 0.4)) }

    // (name, source, aspect, segments, duration, autoZoom, focus jump that no crop can cover in one step)
    let scenarios: [(String, CGSize, RecordingExportAspect, [ZoomSegment], Double, Bool, Bool)] = [
        ("click right edge 1:1", hd, .square1x1, [ZoomSegment(startTime: 1.0, endTime: 3.0, zoomLevel: 2.0, focus: ZoomFocusPoint(x: 0.95, y: 0.5))], 5, true, false),
        ("keyframe 0.2→0.8 1:1 zoom 2×", hd, .square1x1, [ZoomSegment(startTime: 1.0, endTime: 4.0, zoomLevel: 2.0, focus: ZoomFocusPoint(x: 0.2, y: 0.5), focusKeyframes: [kf(1.0, 0.2, 0.5), kf(2.0, 0.8, 0.5)], source: .manual)], 6, true, false),
        ("keyframe 0.2→0.8 1:1 zoom 1.2×", hd, .square1x1, [ZoomSegment(startTime: 1.0, endTime: 4.0, zoomLevel: 1.2, focus: ZoomFocusPoint(x: 0.2, y: 0.5), focusKeyframes: [kf(1.0, 0.2, 0.5), kf(2.0, 0.8, 0.5)], source: .manual)], 6, true, true),
        ("typing keyframes every 0.25 s 1:1", hd, .square1x1, [ZoomSegment(startTime: 1.0, endTime: 4.2, zoomLevel: 1.8, focus: ZoomFocusPoint(x: 0.3, y: 0.4), focusKeyframes: typing, source: .typing)], 6, true, false),
        ("back-to-back opposite segments 1:1", hd, .square1x1, [
            ZoomSegment(startTime: 1.0, endTime: 2.0, zoomLevel: 2.0, focus: ZoomFocusPoint(x: 0.1, y: 0.2)),
            ZoomSegment(startTime: 2.1, endTime: 3.5, zoomLevel: 2.0, focus: ZoomFocusPoint(x: 0.9, y: 0.8)),
        ], 5, true, false),
        ("keyframe 0.1 s before segment end 1:1", hd, .square1x1, [ZoomSegment(startTime: 1.0, endTime: 2.5, zoomLevel: 2.0, focus: ZoomFocusPoint(x: 0.2, y: 0.5), focusKeyframes: [kf(1.0, 0.2, 0.5), kf(2.4, 0.85, 0.5)], source: .manual)], 5, true, false),
        ("portrait → 16:9 keyframe y 0.1→0.9", CGSize(width: 1080, height: 1920), .wide16x9, [ZoomSegment(startTime: 1.0, endTime: 4.0, zoomLevel: 1.5, focus: ZoomFocusPoint(x: 0.5, y: 0.1), focusKeyframes: [kf(1.0, 0.5, 0.1), kf(2.0, 0.5, 0.9)], source: .manual)], 6, true, true),
        ("ultrawide → 1:1 click", CGSize(width: 3440, height: 1440), .square1x1, [ZoomSegment(startTime: 0.3, endTime: 2.0, zoomLevel: 1.4, focus: ZoomFocusPoint(x: 0.97, y: 0.5))], 4, true, false),
        ("zoom off 1:1", hd, .square1x1, [ZoomSegment(startTime: 1.0, endTime: 2.0, zoomLevel: 2.0, focus: ZoomFocusPoint(x: 0.9, y: 0.5))], 3, false, false),
        ("segment at t = 0 1:1", hd, .square1x1, [ZoomSegment(startTime: 0.0, endTime: 2.0, zoomLevel: 2.0, focus: ZoomFocusPoint(x: 0.95, y: 0.5))], 3, true, false),
    ]
    for (name, source, aspect, segments, duration, autoZoom, unreachableJump) in scenarios {
        let r = issue97MeasureReframeMotion(source: source, aspect: aspect, segments: segments, duration: duration, autoZoom: autoZoom)
        print("  #97 motion \(name): crop ≤ \(String(format: "%.3f", r.maxCropStep))/frame (camera ≤ \(String(format: "%.3f", r.maxCameraStep))), focus visible \(r.visibleFrames), outside \(r.outsideFrames) (max \(String(format: "%.3f", r.maxOutsideDistance)) crop)")
        check(r.speedViolations == 0, "#97 motion \(name): crop never outruns camera + \(RecordingReframeTimeline.maxExtraSpeed) crop/frame (\(r.speedViolations) violations)")
        check(r.leavesCamera == 0, "#97 motion \(name): crop stays inside camera and source")
        if unreachableJump {
            // The new focus is visible right away, farther than the crop can travel in one frame:
            // the crop moves at its speed limit, focus sits briefly just outside instead of a jump cut.
            check(r.outsideFrames <= 20 && r.maxOutsideDistance < 0.4, "#97 motion \(name): focus outside only briefly near the edge (\(r.outsideFrames) frames, \(String(format: "%.3f", r.maxOutsideDistance)) crop)")
        } else {
            check(r.outsideFrames == 0, "#97 motion \(name): visible focus always inside crop (\(r.outsideFrames)/\(r.visibleFrames))")
        }
        if autoZoom { check(r.visibleFrames > 0, "#97 motion \(name): focus visible in some frames") }
    }

    // Every sweep source and aspect: edge click, corner typing, manual keyframe pan.
    let mixed = [
        ZoomSegment(startTime: 1.0, endTime: 3.0, zoomLevel: 2.0, focus: ZoomFocusPoint(x: 0.96, y: 0.30), source: .click),
        ZoomSegment(startTime: 4.0, endTime: 6.5, zoomLevel: 2.5, focus: ZoomFocusPoint(x: 0.04, y: 0.92), source: .typing),
        ZoomSegment(startTime: 7.5, endTime: 11.0, zoomLevel: 1.6, focus: ZoomFocusPoint(x: 0.55, y: 0.45), focusKeyframes: [kf(7.5, 0.55, 0.45), kf(9.0, 0.85, 0.70)], source: .manual),
    ]
    for source in issue97SweepSources {
        for aspect in RecordingExportAspect.allCases {
            let r = issue97MeasureReframeMotion(source: source, aspect: aspect, segments: mixed, duration: 12)
            let label = "\(Int(source.width))×\(Int(source.height)) \(aspect.title)"
            // The manual keyframe pan (0.55→0.85, 0.45→0.70) keeps both points in the 1.6× camera; when the
            // crop is under half the camera (ultrawide 1:1, portrait 16:9) no crop can hold both, so the
            // crop slides at its speed limit and the focus is briefly just outside instead of a jump cut.
            let srcAspect = Double(source.width) / Double(source.height)
            let cropShare = min(aspect.ratio / srcAspect, srcAspect / aspect.ratio)
            if cropShare >= 0.5 {
                check(r.visibleFrames > 300 && r.outsideFrames == 0, "#97 motion mixed \(label): visible focus inside crop (\(r.outsideFrames)/\(r.visibleFrames))")
            } else {
                check(r.visibleFrames > 300 && r.outsideFrames <= 12 && r.maxOutsideDistance < 1.0, "#97 motion mixed \(label): focus outside only briefly at an unreachable keyframe jump (\(r.outsideFrames) frames, \(String(format: "%.3f", r.maxOutsideDistance)) crop)")
            }
            if r.outsideFrames > 0 { print("  #97 motion mixed \(label): \(r.outsideFrames) frames outside, max \(String(format: "%.3f", r.maxOutsideDistance)) crop") }
            check(r.speedViolations == 0 && r.leavesCamera == 0, "#97 motion mixed \(label): no jump cuts, crop inside camera (\(r.speedViolations), \(r.leavesCamera))")
        }
    }

    // No zoom plan: centre crop for the whole clip.
    let idle = RecordingReframeTimeline(duration: 2, segments: [], cameraTimeline: nil, sourceSize: hd, aspect: .square1x1)
    let centre = RecordingReframeGeometry.cropRect(sourceSize: hd, aspect: .square1x1, focus: nil)
    check(stride(from: 0.0, through: 2.0, by: 0.1).allSatisfy { idle.cropRect(camera: .fullFrame, at: $0, sourceSize: hd, aspect: .square1x1) == centre }, "#97 motion: no zoom keeps the centre crop")

    // Bake cost for a 60-minute recording with a segment every 8 s.
    var long: [ZoomSegment] = []
    var t = 2.0
    while t < 3600 {
        long.append(ZoomSegment(startTime: t, endTime: t + 3, zoomLevel: 2.0, focus: ZoomFocusPoint(x: Double(Int(t) % 10) / 10, y: 0.5)))
        t += 8
    }
    let clock = ContinuousClock()
    let start = clock.now
    let bakedLong = RecordingReframeTimeline(duration: 3600, segments: long, cameraTimeline: nil, sourceSize: hd, aspect: .square1x1)
    let bakeTime = clock.now - start
    print("  #97 motion: 60 min bake with \(long.count) segments took \(bakeTime) (\(3600 * 60 + 1) samples, ~\((3600 * 60 + 1) * 16 / 1_000_000) MB)")
    check(bakeTime < .seconds(10) && bakedLong.cropCenter(at: 1800).x.isFinite, "#97 motion: 60 min bake finishes in reasonable time")
}

private func testExportPresetResolverIssue97() throws {
    print("Test: Issue #97 — export preset resolver, README GIF size fit, custom preset store")

    let source = RecordingExportSourceInfo(size: CGSize(width: 2640, height: 1160), frameRate: 30, duration: 12.0, hasAudioTrack: true)
    var base = RecordingExportConfig.default
    base.codec = .hevc
    base.cursorStyle.size = .normal
    base.frameStyle = .framedDefault
    base.frameStyle.background = RecordingFrameBackgroundPreset.ocean.background

    let social = RecordingExportPreset.social.resolve(source: source, base: base)
    check(social.format == .mp4 && social.renderConfig.codec == .h264, "#97 Social: MP4 H.264")
    check(social.outputSize == CGSize(width: 1920, height: 1080), "#97 Social 16:9: 1920×1080 (got \(social.outputSize))")
    check(social.renderConfig.aspect == .wide16x9 && social.frameRate == 30, "#97 Social: 16:9 framing at source fps")
    check(social.durationHintSeconds == 120 && !social.exceedsDurationHint, "#97 Social: 2 min hint not exceeded by 12 s clip")
    check(social.renderConfig.cursorStyle.size == .normal && social.renderConfig.frameStyle == base.frameStyle, "#97 Social keeps the user's cursor and frame style")
    let socialSquare = RecordingExportPreset.social.resolve(source: source, base: base, socialAspect: .square1x1)
    check(socialSquare.outputSize == CGSize(width: 1080, height: 1080), "#97 Social 1:1: 1080×1080 (got \(socialSquare.outputSize))")
    var portrait = source
    portrait.size = CGSize(width: 1080, height: 1920)
    let socialPortrait = RecordingExportPreset.social.resolve(source: portrait)
    check(socialPortrait.renderConfig.aspect == .square1x1 && socialPortrait.outputSize == CGSize(width: 1080, height: 1080), "#97 Social: portrait source defaults to 1:1 (got \(socialPortrait.outputSize))")
    check(RecordingExportPreset.social.resolve(source: portrait, socialAspect: .wide16x9).renderConfig.aspect == .wide16x9, "#97 Social: explicit aspect overrides the orientation default")
    check(RecordingExportAspect.socialDefault(for: CGSize(width: 1080, height: 1080)) == .square1x1 && RecordingExportAspect.socialDefault(for: CGSize(width: 5120, height: 1440)) == .wide16x9, "#97 Social: square → 1:1, ultrawide → 16:9")
    var longSource = source
    longSource.duration = 150
    check(RecordingExportPreset.social.resolve(source: longSource).exceedsDurationHint, "#97 Social: 150 s clip exceeds the 2 min hint")

    let demo = RecordingExportPreset.productDemo.resolve(source: source, base: base)
    check(demo.format == .mp4 && demo.outputSize == CGSize(width: 2640, height: 1160) && demo.frameRate == 60, "#97 Product demo: source resolution at 60 fps")
    check(demo.renderConfig.frameRate == 60 && demo.renderConfig.aspect == nil, "#97 Product demo: config carries the 60 fps override and no reframe")
    var oneFPS = RecordingExportConfig.default
    oneFPS.frameRate = 1
    check(oneFPS.resolvedFrameRateOverride == 2 && RecordingExportPresetPlan.mp4(renderConfig: oneFPS, source: source).frameRate == 2, "#97: 1 fps override clamps to the supported 2 fps (reported == used)")
    check(RecordingRenderPlan.resolveFrameRate(overrideFrameRate: oneFPS.resolvedFrameRateOverride, eventLog: nil, trackFrameRate: 30) == 2, "#97: render plan uses the clamped override")
    var gifBase = base
    gifBase.aspect = .square1x1
    gifBase.frameRate = 60
    let gifFromReframed = RecordingExportPreset.readmeGIF.resolve(source: source, base: gifBase)
    check(gifFromReframed.renderConfig.aspect == nil && gifFromReframed.renderConfig.frameRate == nil, "#97 README GIF: drops MP4-only aspect/fps from the base config")

    let original = RecordingExportPreset.original.resolve(source: source, base: base)
    check(original.format == .mp4 && original.outputSize == CGSize(width: 2640, height: 1160) && original.frameRate == 30, "#97 Original: source resolution and fps")
    check(original.renderConfig.codec == .hevc && original.renderConfig.frameRate == nil, "#97 Original keeps the user's codec and source fps")

    let gif = RecordingExportPreset.readmeGIF.resolve(source: source, base: base)
    check(gif.format == .gif && gif.gifConfig?.clampedMaxWidth == 800 && gif.frameRate == 15, "#97 README GIF: 800 px wide at 15 fps when it fits")
    check(gif.outputSize.width <= 800 && gif.fitsSizeTarget && gif.estimatedBytes <= 10_000_000, "#97 README GIF: estimate under 10 MB (got \(gif.estimatedBytes))")
    check(gif.renderConfig.aspect == nil && gif.renderConfig.frameRate == nil, "#97 README GIF: render config has no MP4 overrides")

    // Size estimates come from the shared estimator.
    check(social.estimatedBytes == RecordingExportSizeEstimator.estimatedMP4Bytes(codec: .h264, outputSize: social.outputSize, frameRate: 30, duration: 12, hasAudioTrack: true), "#97: Social estimate uses the MP4 estimator")
    check(demo.estimatedBytes == RecordingExportSizeEstimator.estimatedMP4Bytes(codec: .h264, outputSize: CGSize(width: 2640, height: 1160), frameRate: 60, duration: 12, hasAudioTrack: true), "#97: Product demo estimate is the 60 fps H.264 source-size estimate")
    check(demo.estimatedBytes > original.estimatedBytes, "#97: 60 fps demo estimate exceeds the 30 fps Original estimate")
    check(gif.estimatedBytes == RecordingExportSizeEstimator.estimatedGIFBytes(config: gif.gifConfig!, sourceSize: source.size, duration: 12), "#97: GIF estimate uses the GIF estimator")

    // README GIF size fit: longer clips step width down first, then fps, until the estimate fits.
    var previous = gif
    for duration in [20.0, 30.0, 40.0, 50.0, 60.0] {
        var s = source
        s.duration = duration
        let plan = RecordingExportPreset.readmeGIF.resolve(source: s)
        check(plan.fitsSizeTarget, "#97 README GIF \(Int(duration)) s: fits 10 MB (\(plan.gifConfig!.clampedMaxWidth) px @ \(plan.frameRate) fps, \(plan.estimatedBytes) B)")
        check(plan.gifConfig!.clampedMaxWidth >= 480 && plan.frameRate >= 10, "#97 README GIF \(Int(duration)) s: stays within width/fps limits")
        let lowered = plan.gifConfig!.clampedMaxWidth < previous.gifConfig!.clampedMaxWidth || plan.frameRate < previous.frameRate
        let same = plan.gifConfig == previous.gifConfig
        check(lowered || same, "#97 README GIF \(Int(duration)) s: settings only go down as duration grows")
        previous = plan
    }
    var huge = source
    huge.size = CGSize(width: 1080, height: 1920)
    huge.duration = 300
    let hugePlan = RecordingExportPreset.readmeGIF.resolve(source: huge)
    check(!hugePlan.fitsSizeTarget && hugePlan.exceedsGIFDurationCap, "#97 README GIF: 300 s portrait clip flags both size target and duration cap")
    var tall = source
    tall.size = CGSize(width: 1080, height: 1920)
    tall.duration = 60
    let impossible = RecordingExportPreset.readmeGIF.resolve(source: tall)
    check(!impossible.fitsSizeTarget, "#97 README GIF: 60 s portrait clip reports it can't fit 10 MB")
    check(impossible.gifConfig!.clampedMaxWidth == 480 && impossible.frameRate == 10, "#97 README GIF: can't-fit result is the smallest allowed candidate")

    // Custom presets: save, overwrite by name, remove, last used, JSON round trip.
    var store = RecordingExportPresetStore()
    check(store.effectiveLastUsedPresetID == .builtIn(.original), "#97 store: defaults to Original")
    check(store.save(name: "   ", format: .mp4, renderConfig: base) == nil, "#97 store: blank name rejected")
    let weekly = try unwrap(store.save(name: "  Weekly update ", format: .mp4, renderConfig: social.renderConfig), "#97 store: save Weekly update")
    check(weekly.name == "Weekly update", "#97 store: name trimmed")
    let docs = try unwrap(store.save(name: "Docs clip", format: .gif, renderConfig: base, gifConfig: RecordingGIFExportConfig(maxWidth: 640, frameRate: 12, loopCount: 0)), "#97 store: save Docs clip")
    let replaced = try unwrap(store.save(name: "weekly UPDATE", format: .mp4, renderConfig: demo.renderConfig), "#97 store: overwrite by name")
    check(replaced.id == weekly.id && store.customPresets.count == 2 && store.preset(id: weekly.id)?.renderConfig.frameRate == 60, "#97 store: same name overwrites in place")
    store.markUsed(.custom(docs.id))
    let data = try store.encodedJSON()
    let decoded = try RecordingExportPresetStore.decode(fromJSON: data)
    check(decoded == store, "#97 store: JSON round trip")
    check(decoded.effectiveLastUsedPresetID == .custom(docs.id), "#97 store: last used custom preset remembered")
    let docsPlan = try unwrap(decoded.preset(id: docs.id), "#97 store: Docs clip present").resolve(source: source)
    check(docsPlan.format == .gif && docsPlan.outputSize.width == 640 && docsPlan.frameRate == 12, "#97 store: custom GIF preset resolves to its own settings")
    let idJSON = String(decoding: try JSONEncoder().encode(RecordingExportPresetID.builtIn(.readmeGIF)), as: UTF8.self)
    check(idJSON.contains("\"builtIn\"") && idJSON.contains("\"readmeGIF\""), "#97 store: preset ID saved format uses case names (\(idJSON))")
    store.remove(id: docs.id)
    check(store.lastUsedPresetID == nil && store.effectiveLastUsedPresetID == .builtIn(.original), "#97 store: removing last used preset falls back to Original")
    store.markUsed(.builtIn(.readmeGIF))
    check(try RecordingExportPresetStore.decode(fromJSON: store.encodedJSON()).effectiveLastUsedPresetID == .builtIn(.readmeGIF), "#97 store: built-in last used round trips")

    // Backward compatibility: configs saved before #97 decode without frameRate/aspect, and encode identically.
    // Literal payload: `RecordingExportConfig.default` encoded (sorted keys) by the pre-#97 type on main,
    // with #127's medium hold (1.2 s) and session gap (2 s).
    let preIssue97JSON = #"{"autoZoomEnabled":true,"codec":"h264","cursorStyle":{"hideWhenIdle":true,"idleHideDelaySeconds":2.5,"showClickHighlight":true,"size":"large","smoothingEnabled":true},"frameStyle":{"background":{"gradient":{"bottomTrailing":{"alpha":1,"blue":0.16,"green":0.1,"red":0.08},"topLeading":{"alpha":1,"blue":0.28,"green":0.18,"red":0.14}}},"cornerRadius":18,"isEnabled":false,"paddingFraction":0.06,"shadowOpacity":0.35,"shadowRadius":24},"plannerConfig":{"adaptiveZoomMargin":0.14,"adaptiveZoomWindowSeconds":2,"antiPumpMinGapSeconds":1.6,"bigJumpDistance":0.4,"bigJumpZoomFactor":0.82,"dragMinDistance":0.03,"dwellDedupeDistance":0.028,"dwellIdleZoomOutSeconds":1,"dwellMaxSpeed":0.045,"dwellMinApproachSpeed":0.25,"dwellMinDurationSeconds":0.6,"dwellMinTravelDistance":0.028,"dwellRadius":0.016,"dwellScanMaxGapSeconds":2,"dwellScanMaxStepDistance":0.22,"idleZoomOutSeconds":1.2,"keyframePanThreshold":0.02,"leadInSeconds":0.18,"maxSessionDurationSeconds":15,"minAdaptiveZoomLevel":1.25,"minSegmentDurationSeconds":0.9,"scrollBurstMaxGapSeconds":0.45,"scrollBurstMinMagnitude":12,"sensitivity":"medium","sessionGapSeconds":2,"style":"follow","typingBurstMaxGapSeconds":1,"typingBurstMinKeyCount":3,"typingCaretLookbackSeconds":15,"zoomLevel":1.8},"resolution":"source","showKeyboardShortcuts":true}"#
    let reloaded = try JSONDecoder().decode(RecordingExportConfig.self, from: Data(preIssue97JSON.utf8))
    check(reloaded == .default && reloaded.frameRate == nil && reloaded.aspect == nil, "#97: pre-#97 config JSON decodes to the default with no overrides")
    let sortedEncoder = JSONEncoder()
    sortedEncoder.outputFormatting = [.sortedKeys]
    // #128 removed four dead planner keys; everything else re-encodes byte-identical.
    let preIssue97WithoutRemovedKeys = preIssue97JSON
        .replacingOccurrences(of: #""adaptiveZoomMargin":0.14,"adaptiveZoomWindowSeconds":2,"#, with: "")
        .replacingOccurrences(of: #""bigJumpDistance":0.4,"bigJumpZoomFactor":0.82,"#, with: "")
    check(String(decoding: try sortedEncoder.encode(reloaded), as: UTF8.self) == preIssue97WithoutRemovedKeys, "#97: default config re-encodes byte-identical to the pre-#97 payload minus #128's removed keys")
}

private func unwrap<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else {
        check(false, message)
        throw NSError(domain: "Issue97", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    return value
}

/// Writes a screen-like fixture: a text document page (pseudo-glyph words, headings, a sidebar)
/// scrolling a few pixels per frame, the typical content of a product or docs recording.
private func issue97GenerateScrollingDocumentMP4(at url: URL, width: Int, height: Int, fps: Int, frameCount: Int, scrollPixelsPerFrame: Int) async throws {
    // Read, then scroll: the page moves during the first third of each second and rests otherwise.
    let scrollFramesPerSecond = max(1, fps / 3)
    func scrollOffset(atFrame frame: Int) -> Int {
        let fullSeconds = frame / fps
        let inSecond = min(frame % fps, scrollFramesPerSecond)
        return (fullSeconds * scrollFramesPerSecond + inSecond) * scrollPixelsPerFrame
    }
    let docHeight = height + scrollOffset(atFrame: frameCount) + 1
    let bytesPerRow = width * 4
    var doc = [UInt8](repeating: 0, count: bytesPerRow * docHeight)
    var rng: UInt64 = 0x9E37_79B9_7F4A_7C15
    func next() -> Int {
        rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int(truncatingIfNeeded: rng >> 33)
    }
    func fill(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8) {
        for y in max(0, y0)..<min(docHeight, y1) {
            let row = y * bytesPerRow
            for x in max(0, x0)..<min(width, x1) {
                let o = row + x * 4
                doc[o] = b; doc[o + 1] = g; doc[o + 2] = r; doc[o + 3] = 255
            }
        }
    }
    fill(0, 0, width, docHeight, 250, 250, 252)
    let sidebar = width / 6
    fill(0, 0, sidebar, docHeight, 236, 238, 242)
    var y = 24
    while y < docHeight - 24 {
        let isHeading = next() % 9 == 0
        let lineHeight = isHeading ? 22 : 13
        // Sidebar entry.
        if next() % 3 == 0 { fill(24, y, 24 + 40 + next() % (sidebar - 80), y + 9, 120, 124, 135) }
        // Docs-style reading column (max width ~45 % of the screen) with ragged line ends.
        let columnLeft = sidebar + 64
        var x = columnLeft
        let right = columnLeft + (width * 45 / 100) - next() % (width / 8)
        while x < right {
            let wordWidth = 14 + next() % 70
            let shade: UInt8 = isHeading ? 30 : 60
            // Glyph strokes: pseudo-random 1-3 px columns so words carry letter-like detail.
            var gx = x
            while gx < min(x + wordWidth, right) {
                let stroke = 1 + next() % 3
                let top = y + (next() % 4 == 0 ? 0 : lineHeight / 4)
                fill(gx, top, gx + stroke, y + lineHeight, shade, shade, shade + 10)
                gx += stroke + 1 + next() % 2
            }
            x += wordWidth + 7
        }
        if next() % 23 == 0 {
            // Occasional coloured code block or image card.
            let blockHeight = 60 + next() % 120
            fill(columnLeft, y + lineHeight + 8, columnLeft + width * 45 / 100, y + lineHeight + 8 + blockHeight, UInt8(40 + next() % 180), UInt8(60 + next() % 150), UInt8(90 + next() % 150))
            y += blockHeight + 16
        }
        y += lineHeight + (isHeading ? 18 : 11) + (next() % 6 == 0 ? 28 : 0)
    }

    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: width * height * 8, AVVideoMaxKeyFrameIntervalKey: fps],
    ])
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
    ])
    writer.add(input)

    // Stereo AAC at the bitrate the estimator assumes (the exporter passes AAC through).
    let sampleRate = 48_000
    let totalAudioSamples = frameCount * sampleRate / fps
    let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 2,
        AVEncoderBitRateKey: 192_000,
    ])
    audioInput.expectsMediaDataInRealTime = false
    writer.add(audioInput)
    var asbd = AudioStreamBasicDescription(
        mSampleRate: Float64(sampleRate), mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0
    )
    var audioFormat: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &audioFormat)
    guard let audioFormat else { throw NSError(domain: "Issue97Fixture", code: 5) }

    guard writer.startWriting() else { throw writer.error ?? NSError(domain: "Issue97Fixture", code: 1) }
    writer.startSession(atSourceTime: .zero)
    guard let pool = adaptor.pixelBufferPool else { throw NSError(domain: "Issue97Fixture", code: 2) }

    var frame = 0
    var audioSample = 0
    var videoDone = false
    var audioDone = false
    let clock = ContinuousClock()
    var lastProgress = clock.now
    while !videoDone || !audioDone {
        var didWork = false
        if !videoDone, input.isReadyForMoreMediaData {
            if frame < frameCount {
                autoreleasepool {
                    var bufferOut: CVPixelBuffer?
                    guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &bufferOut) == kCVReturnSuccess, let buffer = bufferOut else { return }
                    CVPixelBufferLockBaseAddress(buffer, [])
                    if let base = CVPixelBufferGetBaseAddress(buffer) {
                        let dstRow = CVPixelBufferGetBytesPerRow(buffer)
                        let offset = scrollOffset(atFrame: frame)
                        doc.withUnsafeBytes { raw in
                            let src = raw.baseAddress!
                            for row in 0..<height {
                                memcpy(base.advanced(by: row * dstRow), src.advanced(by: (row + offset) * bytesPerRow), bytesPerRow)
                            }
                        }
                    }
                    CVPixelBufferUnlockBaseAddress(buffer, [])
                    _ = adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)))
                }
                frame += 1
            } else {
                input.markAsFinished()
                videoDone = true
            }
            didWork = true
        }
        if !audioDone, audioInput.isReadyForMoreMediaData {
            if audioSample < totalAudioSamples {
                let count = min(1024, totalAudioSamples - audioSample)
                if let buffer = makeToneSampleBuffer(startSample: audioSample, sampleCount: count, sampleRate: sampleRate, frequencyHz: 440.0, formatDescription: audioFormat) {
                    _ = audioInput.append(buffer)
                }
                audioSample += count
            } else {
                audioInput.markAsFinished()
                audioDone = true
            }
            didWork = true
        }
        if didWork {
            lastProgress = clock.now
        } else {
            if writer.status == .failed || clock.now - lastProgress > .seconds(15) {
                writer.cancelWriting()
                throw writer.error ?? NSError(domain: "Issue97Fixture", code: 3, userInfo: [NSLocalizedDescriptionKey: "Fixture writer stalled at frame \(frame)"])
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
    writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frameCount), timescale: CMTimeScale(fps)))
    await writer.finishWriting()
    guard writer.status == .completed else { throw writer.error ?? NSError(domain: "Issue97Fixture", code: 4) }
}

/// Counts video samples in `url` (passthrough read, no decode).
private func issue97VideoFrameCount(_ url: URL) async throws -> Int {
    let asset = AVURLAsset(url: url)
    guard let track = try await asset.loadTracks(withMediaType: .video).first else { return 0 }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    reader.add(output)
    guard reader.startReading() else { return 0 }
    var count = 0
    while let sample = output.copyNextSampleBuffer() {
        count += CMSampleBufferGetNumSamples(sample)
    }
    return count
}

private func testExportPresetOfflineExportsIssue97() async throws {
    print("Test: Issue #97 — offline export per preset (dimensions, fps, format, size target, estimate accuracy)")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-presets-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    // 1080p source at 30 fps: Social 16:9 / 1:1 crops need no resampling, and Product demo has to
    // actually raise the frame rate to 60. 8 s keeps the click zoom a realistic share of the clip.
    // The estimator doesn't model resampling cost (dense text downscaled 0.9× measured ~0.5×), so
    // that case is left to real-device calibration rather than fitted to this fixture.
    let width = 1920
    let height = 1080
    let fps = 30
    let duration = 8.0
    let frameCount = Int(duration) * fps
    let masterURL = tempDir.appending(path: "MacSnap Recording 2026-12-11 at 10.30.00.mp4")
    let clock = ContinuousClock()
    let fixtureStart = clock.now
    try await issue97GenerateScrollingDocumentMP4(at: masterURL, width: width, height: height, fps: fps, frameCount: frameCount, scrollPixelsPerFrame: 2)
    print("  #97 fixture: \(width)×\(height) @ \(fps) fps, \(duration) s generated in \(clock.now - fixtureStart)")

    // A click near the right edge so Social 1:1 has to follow the zoom focus off-centre.
    let log = makeTestLog(
        width: width,
        height: height,
        duration: duration,
        fps: fps,
        cursorSamples: [
            .init(t: 0.0, x: 960, y: 540, inside: true),
            .init(t: 0.6, x: 1780, y: 420, inside: true),
            .init(t: 4.0, x: 1780, y: 420, inside: true),
        ],
        events: [
            .mouseDown(t: 0.6, x: 1780, y: 420, button: .left, clickCount: 1, inside: true),
            .mouseUp(t: 0.7, x: 1780, y: 420, button: .left, inside: true),
        ]
    )
    try RecordingEventLogWriter.write(log, to: RecordingFileNaming.eventsSidecarURL(for: masterURL))

    let source = RecordingExportSourceInfo(size: CGSize(width: width, height: height), frameRate: Double(fps), duration: duration, hasAudioTrack: true)
    let cases: [(String, RecordingExportPresetPlan)] = [
        ("Social 16:9", RecordingExportPreset.social.resolve(source: source)),
        ("Social 1:1", RecordingExportPreset.social.resolve(source: source, socialAspect: .square1x1)),
        ("README GIF", RecordingExportPreset.readmeGIF.resolve(source: source)),
        ("Product demo", RecordingExportPreset.productDemo.resolve(source: source)),
        ("Original", RecordingExportPreset.original.resolve(source: source)),
    ]

    for (name, plan) in cases {
        let ext = plan.format == .gif ? "gif" : "mp4"
        let outURL = tempDir.appending(path: "Quarterly report \(name.replacingOccurrences(of: ":", with: "x")).\(ext)")
        let start = clock.now
        switch plan.format {
        case .mp4:
            _ = try await RecordingExporter.export(masterVideoURL: masterURL, outputURL: outURL, config: plan.renderConfig)
        case .gif:
            _ = try await RecordingGIFExporter.export(masterVideoURL: masterURL, outputURL: outURL, renderConfig: plan.renderConfig, gifConfig: plan.gifConfig!)
        }
        let elapsed = clock.now - start

        let data = try Data(contentsOf: outURL)
        let actual = Int64(data.count)
        let ratio = Double(plan.estimatedBytes) / Double(max(1, actual))
        print("  #97 \(name): \(Int(plan.outputSize.width))×\(Int(plan.outputSize.height)) @ \(plan.frameRate) fps, actual \(actual) B, estimate \(plan.estimatedBytes) B (\(String(format: "%.2f", ratio))×), export \(elapsed)")
        // Known gap (PR #101 body): the metadata-only estimator doesn't see the extra bits spent while a
        // 1:1 crop pans to follow the zoom focus; on this fixture that preset measures ~0.6×. It keeps a
        // wider bound until the estimator is recalibrated on real exports (#63 follow-up).
        let tolerance = plan.renderConfig.aspect == .square1x1 ? 0.45 : 0.25
        check(ratio >= 1 - tolerance && ratio <= 1 + tolerance, "#97 \(name): estimate within ±\(Int(tolerance * 100)) % of actual (\(String(format: "%.2f", ratio))×)")

        switch plan.format {
        case .mp4:
            check(data.count > 12 && String(decoding: data[4..<8], as: UTF8.self) == "ftyp", "#97 \(name): MP4 container")
            let asset = AVURLAsset(url: outURL)
            let track = try await asset.loadTracks(withMediaType: .video).first
            let size = try await track?.load(.naturalSize) ?? .zero
            let nominal = try await track?.load(.nominalFrameRate) ?? 0
            let assetDuration = try await asset.load(.duration).seconds
            check(size == plan.outputSize, "#97 \(name): output \(size) == planned \(plan.outputSize)")
            check(abs(Double(nominal) - Double(plan.frameRate)) <= 1.0, "#97 \(name): output fps \(nominal) ≈ \(plan.frameRate)")
            check(abs(assetDuration - duration) < 0.1, "#97 \(name): duration kept (\(assetDuration) s)")
            let frames = try await issue97VideoFrameCount(outURL)
            let expectedFrames = Int((duration * Double(plan.frameRate)).rounded())
            check(abs(frames - expectedFrames) <= 2, "#97 \(name): \(frames) frames ≈ \(expectedFrames) (duration × \(plan.frameRate) fps)")
            let videoRange = try await track?.load(.timeRange)
            let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
            let audioRange = try await audioTrack?.load(.timeRange)
            if let videoRange, let audioRange {
                let drift = abs(audioRange.duration.seconds - videoRange.duration.seconds)
                check(drift <= 1.0 / Double(plan.frameRate) + 1e-3, "#97 \(name): audio length matches video within one frame (Δ \(String(format: "%.4f", drift)) s)")
            } else {
                check(false, "#97 \(name): output keeps video and audio tracks")
            }
        case .gif:
            check(data.starts(with: Array("GIF8".utf8)), "#97 \(name): GIF container (\(String(decoding: data.prefix(6), as: UTF8.self)))")
            guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any] else {
                check(false, "#97 \(name): GIF readable")
                continue
            }
            let frames = CGImageSourceGetCount(imageSource)
            let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0
            let h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
            check(CGSize(width: w, height: h) == plan.outputSize && w <= 800, "#97 \(name): \(w)×\(h) == planned, ≤ 800 px wide")
            let gifFPS = Double(frames) / duration
            check(abs(gifFPS - Double(plan.frameRate)) <= 1.0, "#97 \(name): \(frames) frames ≈ \(plan.frameRate) fps")
            check(actual <= RecordingExportPreset.readmeGIFSizeTargetBytes, "#97 \(name): actual size meets the 10 MB target")
        }
    }
}

// MARK: - Issue #96: sensitive text detection engine (redact)

private let redactSampleToken = "ghp_" + "R7tKx3Wq9Zm2Hv8Np4Ys6Bd5Fc3Gj7Lu2Ea9"

private let redactSamples: [(kind: SensitiveTextKind, label: String, text: String)] = [
    (.email, "Support contact:", "ops@example.com"),
    (.phoneNumber, "Front desk:", "+1 555 0100"),
    (.cardNumber, "Corporate card:", "4242 4242 4242 4242"),
    (.apiKey, "Deploy token:", redactSampleToken),
    (.iban, "Payroll account:", "GB82 WEST 1234 5698 7654 32"),
]

private let redactProseLines = [
    "The quarterly report shows revenue rose 12% to $1,299.00 per seat on 2024-03-15.",
    "Version 14.5.1 shipped on March 3, 2025 at 10:30, followed by build 2.0.17 in April.",
    "The Site Manager approved 3 of 4 change orders; total cost was 18,450.75 over 6 weeks.",
    "Level 2 east side opens on 12/09/2025 with 240 desks, 16 rooms and 1 cafe on floor 3.",
]

private func redactMatchedStrings(_ text: String) -> [(SensitiveTextKind, String)] {
    SensitiveTextRules.matches(in: text).map { ($0.kind, String(text[$0.range])) }
}

/// Each line must yield exactly `expected` (kind + exact substring), in order.
private func checkRedactRuleTable(_ table: [(line: String, expected: [(SensitiveTextKind, String)])], _ context: String) {
    for row in table {
        let found = redactMatchedStrings(row.line)
        let matches = found.count == row.expected.count
            && zip(found, row.expected).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        check(matches, "#96 \(context): \"\(row.line)\" → expected \(row.expected.map { "\($0.0):\($0.1)" }), got \(found.map { "\($0.0):\($0.1)" })")
    }
}

/// SplitMix64: deterministic so the statistical rule checks can't flake.
private struct RedactSeededRNG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private func testSensitiveTextRulesIssue96() {
    check(redactSampleToken.count == 40, "#96: token sample is ghp_ + 36 chars")
    checkRedactRuleTable(redactSamples.map { ("\($0.label) \($0.text) (updated weekly)", [($0.kind, $0.text)]) }, "issue samples")

    checkRedactRuleTable([
        ("Ref (555) 010-0100 ok", [(.phoneNumber, "(555) 010-0100")]),
        ("Ref 555-010-0100 ok", [(.phoneNumber, "555-010-0100")]),
        ("Ref 020 7946 0958 ok", [(.phoneNumber, "020 7946 0958")]),
        ("Ref +44 20 7946 0958 ok", [(.phoneNumber, "+44 20 7946 0958")]),
        ("Ref first.last+billing@sub.example.co.uk ok", [(.email, "first.last+billing@sub.example.co.uk")]),
        ("Ref DE89370400440532013000 ok", [(.iban, "DE89370400440532013000")]),
        ("Ref FR14 2004 1010 0505 0001 3M02 606 ok", [(.iban, "FR14 2004 1010 0505 0001 3M02 606")]),
        ("Mail ops@example.com or call +1 555 0100 today", [(.email, "ops@example.com"), (.phoneNumber, "+1 555 0100")]),
        ("Contact ops@example. com today", [(.email, "ops@example. com")]),
        ("Write to ops@example.com. Then call", [(.email, "ops@example.com")]),
    ], "format variants")

    // Email: any case without spaces; a spaced dot only before a common lowercase TLD.
    checkRedactRuleTable([
        ("Mail Ops@Example.Com today", [(.email, "Ops@Example.Com")]),
        ("Mail ops@example.Com today", [(.email, "ops@example.Com")]),
        ("Mail ops@example .com today", [(.email, "ops@example .com")]),
        ("Mail ops@example. io today", [(.email, "ops@example. io")]),
        ("Please contact ops@example. Then we follow up", []),
        ("Please contact ops@example. then we follow up", []),
        ("ops@example. comments are closed", []),
        ("Reach dev@team. OK thanks", []),
        ("ping @team. Join the call", []),
        ("meet at 10@room. ok", []),
        ("font Inter@2x.woff ok", []),
        ("release v2@3.0 notes", []),
    ], "email case and spacing")

    // Cards: neighbouring digits must not hide a valid card.
    checkRedactRuleTable([
        ("Ref 4242-4242-4242-4242 ok", [(.cardNumber, "4242-4242-4242-4242")]),
        ("Ref 4000056655665556 ok", [(.cardNumber, "4000056655665556")]),
        ("Card 4242 4242 4242 4242 12/28 CVC 123", [(.cardNumber, "4242 4242 4242 4242")]),
        ("Visa 4242 4242 4242 4242 2028", [(.cardNumber, "4242 4242 4242 4242")]),
        ("Qty 1 4242 4242 4242 4242", [(.cardNumber, "4242 4242 4242 4242")]),
        ("Amex 3782 822463 10005 exp 09/27", [(.cardNumber, "3782 822463 10005")]),
        ("Ref 4000 0566 5566 5556 ok", [(.cardNumber, "4000 0566 5566 5556")]),
    ], "cards")

    // Digit tables, tracking numbers, ID rows and phone rows are not cards.
    checkRedactRuleTable([
        ("Tracking 9400 1111 2222 3333 4444 55 shipped", []),
        ("Tracking 9400 1000 0000 0000 0000 00 shipped", []),
        ("Order IDs 1001 2002 3003 4004 5005 6006 7007", []),
        ("Serial 1234 5678 9012 3456 7890", []),
        ("Batch 1234 5678 9012 3456 7890 1234 5678 done", []),
    ], "digit tables")

    // Cards beside dates, amounts, ids and short numbers are still found, and win over phones.
    checkRedactRuleTable([
        ("2026-12-01 4242 4242 4242 4242 $49.00", [(.cardNumber, "4242 4242 4242 4242")]),
        ("12/01/2026 4242 4242 4242 4242", [(.cardNumber, "4242 4242 4242 4242")]),
        ("4242 4242 4242 4242 2026-12-01", [(.cardNumber, "4242 4242 4242 4242")]),
        ("4242 4242 4242 4242 49.00", [(.cardNumber, "4242 4242 4242 4242")]),
        ("Order 1042 4000 0566 5566 5556", [(.cardNumber, "4000 0566 5566 5556")]),
        ("#1042 4242424242424242", [(.cardNumber, "4242424242424242")]),
        ("4242 4242 4242 4242 1", [(.cardNumber, "4242 4242 4242 4242")]),
        ("Card 4242 4242 4242 4242 123 done", [(.cardNumber, "4242 4242 4242 4242")]),
        ("Card number 4242 4242 4242 4242 Exp 12/28 CVC 123 ZIP 94107", [(.cardNumber, "4242 4242 4242 4242")]),
        ("4242 4242 4242 4242 12/28 123", [(.cardNumber, "4242 4242 4242 4242")]),
        ("Amex 3782 822463 10005 08/29", [(.cardNumber, "3782 822463 10005")]),
        ("1 4242 4242 4242 4242 2028", [(.cardNumber, "4242 4242 4242 4242")]),
        ("Dec 01 5555 5555 5555 4444 Coffee 4.50", [(.cardNumber, "5555 5555 5555 4444")]),
        ("•••• 4242", []),
        ("Visa ending in 4242", []),
        ("Visa •••• 4242  Expires 12/28", []),
        ("Dec 01 Coffee 4.50", []),
    ], "cards in context")

    // Card next to any context (dates, amounts, ids, years, times, other separators): every
    // card digit is covered by a match, and no phone match overlaps it.
    let card = "4242 4242 4242 4242"
    let cardContexts: [(line: String, card: String)] = [
        ("2026-12-01 \(card) $49.00", card), ("2026-12-01  \(card)  49.00", card), ("12/01/2026 \(card) 49.00", card),
        ("\(card) 2026-12-01", card), ("\(card) 49.00", card), ("\(card) $49.00", card), ("Order 1042 \(card) Paid", card),
        ("#1042 4242424242424242", "4242424242424242"), ("\(card) €49,00", card), ("€49,00 \(card)", card),
        ("Rp 49.000 \(card)", card), ("\(card) Rp 49.000", card), ("\(card) 49.00 USD", card), ("49.00 USD \(card)", card),
        ("Rp 1.250.000 \(card)", card), ("\(card) 1,299.00", card), ("\(card) 1299 USD", card), ("\(card) 1299", card),
        ("2026-12-01 \(card) 2026-12-01", card), ("12/01/2026 \(card) 12/01/2026", card), ("01.12.2026 \(card)", card),
        ("\(card) 01.12.2026", card), ("11 Dec 2026 \(card)", card), ("Dec 11, 2026 \(card) $49.00", card),
        ("2026 \(card)", card), ("\(card) 2026", card), ("\(card) 2026 14:32", card), ("\(card) 12/28", card),
        ("\(card) 2028 123", card),
        ("4242\t4242\t4242\t4242", "4242\t4242\t4242\t4242"), ("4242  4242  4242  4242", "4242  4242  4242  4242"),
        ("4242\u{2003}4242\u{2003}4242\u{2003}4242", "4242\u{2003}4242\u{2003}4242\u{2003}4242"),
        ("4242\u{00A0}4242\u{00A0}4242\u{00A0}4242", "4242\u{00A0}4242\u{00A0}4242\u{00A0}4242"),
        ("2026-12-01\t\(card)\t$49.00", card), ("2026-12-01 | \(card) | 49.00", card),
        ("Card: 4242-4242-4242-4242", "4242-4242-4242-4242"), ("Card:\(card)", card),
        ("Ref 1042 \(card)", card), ("INV-1042 \(card)", card), ("Invoice no. 1042 \(card)", card), ("Txn 2026 1203 \(card)", card),
        ("Order id 1042 \(card)", card), ("Order ID: 1042 \(card)", card), ("ID 1042 \(card)", card),
        ("10:32 \(card)", card), ("2026-12-01 10:32 \(card) 49.00", card), ("\(card) 10:32", card),
        ("3782 822463 10005 2026-12-01", "3782 822463 10005"), ("2026-12-01 3782 822463 10005 $12.00", "3782 822463 10005"),
        ("5555 5555 5555 4444 2028", "5555 5555 5555 4444"), ("4000 0566 5566 5556 Rp 49.000", "4000 0566 5566 5556"),
        ("11 Dec 2026 5555 5555 5555 4444 Rp 49.000", "5555 5555 5555 4444"),
        ("Qty 2 \(card)", card), ("x2 \(card)", card), ("1 \(card)", card), ("\(card) 1", card),
        ("\(card) 0000", card), ("Visa \(card) exp 12/2028", card), ("\(card) 12/2028", card),
        ("Batch \(card) 4242 done", card), ("Lot 7777 \(card) done", card),
    ]
    var cardContextMisses: [String] = []
    for (line, cardText) in cardContexts {
        guard let cardRange = line.range(of: cardText) else { continue }
        let matches = SensitiveTextRules.matches(in: line)
        let covered = matches.contains { $0.kind == .cardNumber && $0.range.lowerBound <= cardRange.lowerBound && $0.range.upperBound >= cardRange.upperBound }
        let phoneOverlap = matches.contains { $0.kind == .phoneNumber && $0.range.overlaps(cardRange) }
        if !covered || phoneOverlap { cardContextMisses.append(line.debugDescription) }
    }
    check(cardContextMisses.isEmpty, "#96: \(cardContexts.count) cards in context fully covered (missed: \(cardContextMisses))")
    var hexRNG = RedactSeededRNG(seed: 40)
    let hexDigits = Array("0123456789abcdef")
    var hexHits = 0
    for _ in 0..<5000 {
        let sha = String((0..<40).map { _ in hexDigits.randomElement(using: &hexRNG)! })
        if !SensitiveTextRules.matches(in: "commit \(sha) landed").isEmpty { hexHits += 1 }
    }
    check(hexHits == 0, "#96: random 40-hex commit hashes never match (\(hexHits)/5000)")

    // Generated Swift mangled symbols, with and without the `$s` marker, are never keys.
    var symbolRNG = RedactSeededRNG(seed: 7)
    let symbolWords = ["Session", "Account", "Sensitive", "Region", "Detector", "Capture", "Editor", "Export", "Preset", "Timeline", "Scroll", "Stitch", "Handler", "Manager", "Library", "Thumbnail"]
    var symbolHits = 0
    for _ in 0..<2000 {
        let type = (0..<3).map { _ in symbolWords.randomElement(using: &symbolRNG)! }.joined()
        let member = symbolWords.randomElement(using: &symbolRNG)!.lowercased()
        let symbol = "s7MacSnap\(type.count)\(type)O\(member.count)\(member)2inSayAA0C6RegionVGSo10CGImageRefa_tYaKFZ"
        for line in ["0 MacSnap 0x0000000104a3c2e8 $\(symbol) + 412", "frame \(symbol.dropFirst()) end"]
            where SensitiveTextRules.matches(in: line).contains(where: { $0.kind == .apiKey }) {
            symbolHits += 1
        }
    }
    check(symbolHits == 0, "#96: generated Swift mangled symbols are never flagged (\(symbolHits)/4000)")
    let phoneRow = "Phones 555 0100 555 0101 555 0102 555 0103"
    check(!SensitiveTextRules.matches(in: phoneRow).contains { $0.kind == .cardNumber }, "#96: phone row is not a card")
    var digitTableRNG = RedactSeededRNG(seed: 96)
    for groupCount in [5, 6, 8] {
        var cardHits = 0
        for _ in 0..<2000 {
            let row = (0..<groupCount).map { _ in String(format: "%04d", Int.random(in: 0...9999, using: &digitTableRNG)) }
            if SensitiveTextRules.matches(in: "Ref \(row.joined(separator: " ")) ok").contains(where: { $0.kind == .cardNumber }) { cardHits += 1 }
        }
        // Edge spans of a 5-group row look exactly like `<card> 1299` or `2026 <card>`, which must
        // match; issuer prefix + Luhn keep that near 5%. Six or more groups read as a table.
        let limit = [5: 140, 6: 20, 8: 0][groupCount]!
        check(cardHits <= limit, "#96: rows of \(groupCount) random 4-digit groups: \(cardHits)/2000 read as cards (limit \(limit))")
        print("#96: rows of \(groupCount) random 4-digit groups read as cards \(cardHits)/2000")
    }

    // API keys: vendor prefixes and random strings in; code names and paths out.
    checkRedactRuleTable([
        ("key sk_live_4eC39HqLyjWDarjtT1zdp7dc set", [(.apiKey, "sk_live_4eC39HqLyjWDarjtT1zdp7dc")]),
        ("key sk_test_4eC39HqLyjWDarjtT1zdp7dc set", [(.apiKey, "sk_test_4eC39HqLyjWDarjtT1zdp7dc")]),
        ("key rk_live_4eC39HqLyjWDarjtT1zdp7dc set", [(.apiKey, "rk_live_4eC39HqLyjWDarjtT1zdp7dc")]),
        ("key sk-proj-Ab3dEf6hIj9kLm2nOp5qRs8tUv1wXy4z set", [(.apiKey, "sk-proj-Ab3dEf6hIj9kLm2nOp5qRs8tUv1wXy4z")]),
        ("key sk-Ab3dEf6hIj9kLm2nOp5qRs8tUv1wXy4zAb3d set", [(.apiKey, "sk-Ab3dEf6hIj9kLm2nOp5qRs8tUv1wXy4zAb3d")]),
        ("key gho_Ab3dEf6hIj9kLm2nOp5qRs8tUv1wXy4zAb3d set", [(.apiKey, "gho_Ab3dEf6hIj9kLm2nOp5qRs8tUv1wXy4zAb3d")]),
        ("key ghs_Ab3dEf6hIj9kLm2nOp5qRs8tUv1wXy4zAb3d set", [(.apiKey, "ghs_Ab3dEf6hIj9kLm2nOp5qRs8tUv1wXy4zAb3d")]),
        ("key github_pat_11ABCDEFG0abcdefghijkl_mnop set", [(.apiKey, "github_pat_11ABCDEFG0abcdefghijkl_mnop")]),
        ("key glpat-Ab3dEf6hIj9kLm2nOp5q set", [(.apiKey, "glpat-Ab3dEf6hIj9kLm2nOp5q")]),
        ("key whsec_Ab3dEf6hIj9kLm2nOp5qRs8t set", [(.apiKey, "whsec_Ab3dEf6hIj9kLm2nOp5qRs8t")]),
        ("key xoxb-1234567890-Ab3dEf6hIj set", [(.apiKey, "xoxb-1234567890-Ab3dEf6hIj")]),
        ("key xoxp-1234567890-Ab3dEf6hIj set", [(.apiKey, "xoxp-1234567890-Ab3dEf6hIj")]),
        ("key xapp-1-A0123456789-Ab3dEf6hIj set", [(.apiKey, "xapp-1-A0123456789-Ab3dEf6hIj")]),
        ("key AKIAIOSFODNN7EXAMPLE set", [(.apiKey, "AKIAIOSFODNN7EXAMPLE")]),
        ("key ASIAIOSFODNN7EXAMPLE set", [(.apiKey, "ASIAIOSFODNN7EXAMPLE")]),
        ("key AIzaSyAb3dEf6hIj9kLm2nOp5qRs8tUv1wXy4zA set", [(.apiKey, "AIzaSyAb3dEf6hIj9kLm2nOp5qRs8tUv1wXy4zA")]),
        ("key x9Qm4Lr7Tz2Wb8Kc5Nv3Hd6Jf1Sg0Ypa set", [(.apiKey, "x9Qm4Lr7Tz2Wb8Kc5Nv3Hd6Jf1Sg0Ypa")]),
        ("AWS secret wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", [(.apiKey, "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY")]),
        ("secret 8f3kQ2mZr7xT4vNw9pL1sY6hB0cJ5dGa", [(.apiKey, "8f3kQ2mZr7xT4vNw9pL1sY6hB0cJ5dGa")]),
        ("prodApiToken3f9KxQ7mZpL2vR8sT1wY4bN6c", [(.apiKey, "prodApiToken3f9KxQ7mZpL2vR8sT1wY4bN6c")]),
        ("STRIPE_SECRET=Xk9mQ2vL7pR4tW8zB3nH6cJ1fD5gS0aY", [(.apiKey, "Xk9mQ2vL7pR4tW8zB3nH6cJ1fD5gS0aY")]),
        ("x-api-key: live_Mx7Rt2Kp9Wq4Zv8Nb3Hc6Jd1Fg5Ls0Ya", [(.apiKey, "live_Mx7Rt2Kp9Wq4Zv8Nb3Hc6Jd1Fg5Ls0Ya")]),
    ], "api keys")

    // Checksum failures, code names, paths and look-alikes are rejected.
    checkRedactRuleTable([
        ("Card 4242 4242 4242 4241 was declined.", []),
        ("Account GB82 WEST 1234 5698 7654 33 is closed.", []),
        ("Commit 3f786850e387550fdab836ed7e6dc881de23001b landed.", []),
        ("Order 1234567890123 shipped.", []),
        ("Run testSensitiveRegionDetectorIssue96 again", []),
        ("Open RecordingExportPresetStore2Tests now", []),
        ("Call makeVideoCompositionInstructionV2ForTrack here", []),
        ("Saved to /Users/ops/Documents/Q3Reports2025/Finance today", []),
        ("Edit src/components/UserProfileCard2/index next", []),
        ("Asset icon@2x.png and logo@3x.jpg exported", []),
        ("Tracking 123456789012345678901234 shipped", []),
        ("uuid 123e4567-e89b-12d3-a456-426614174000 ok", []),
        ("sha256 9F86D081884C7D659A2FEAA0C55AD015A3BF4F1B2B0B822CD15D6C15B0F00A08", []),
        ("class NSAccessibilityCustomRotorItemResult2D now", []),
        ("const AUTH_TOKEN_REFRESH_INTERVAL_MS_2024_V2 = 3", []),
        ("Edit Sources/QuarterlyReport/Views/SummaryView2.swift now", []),
        ("testSensitiveRegionDetectorIssue96WithDarkMode", []),
        ("kCGImageAlphaPremultipliedLast2DContextRef", []),
        ("password=CorrectHorseBatteryStaple2024Secure", []),
        ("commit 9fceb02d0ae598e95dc970b74767f19372d61af8", []),
        ("UUID 123E4567-E89B-12D3-A456-426614174000", []),
        ("0   MacSnap  0x0000000104a3c2e8 $s7MacSnap23SensitiveRegionDetectorO7regions2inSayAA0C6RegionVGSo10CGImageRefa_tYaKFZ + 412", []),
        ("1   libswift_Concurrency.dylib 0x00000001a2f0c1b4 $ss27withThrowingTaskGroupOfType9returning4bodyq_xm_q_mq_ScgyxGzYaKXEtYaKs8SendableRzlF + 96", []),
        ("7MacSnap23SensitiveRegionDetectorO7regions2inSayAA0C6RegionVGSo10CGImageRefa", []),
        ("IMG_20261211_132804_HDR_Portrait.jpg", []),
        ("\"integrity\": \"sha512-Kq5sNDMKaFjpmzzI5KOEeJnAuBVjrrRo4FeHdjD/ap6lx/T2wWumHw0Gk2lHq3t9pPCCQAwmCqA1FJMJk3Bpww==\"", []),
        ("onboarding.permissions.screenRecording.description", []),
        ("settings.privacy.autoRedactSensitiveTextOnCapture", []),
        ("com.example.macsnap.SensitiveRegionDetector.tileGate", []),
        ("ff.redactEngine.autoDetectSensitiveText.v2", []),
        ("Test Case '-[MacSnapTests.SensitiveRegionDetectorTests testRegionsInMacBookFixtureFindsCard]' passed (1.204 seconds).", []),
        ("docker.io/library/postgres:16.4-bookworm@sha256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08", []),
        ("Built MacSnap-1.4.0-arm64-Build20261211.dmg", []),
    ], "rejections")

    // Recall on random secrets (fixed seed): fully covered as one key.
    var secretRNG = RedactSeededRNG(seed: 66)
    let alphanumeric = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
    let base64 = alphanumeric + ["+", "/"]
    for (name, alphabet, length) in [("alnum32", alphanumeric, 32), ("alnum40", alphanumeric, 40), ("alnum64", alphanumeric, 64), ("base64-40", base64, 40)] {
        var found = 0
        let trials = 2000
        for _ in 0..<trials {
            let secret = String((0..<length).map { _ in alphabet.randomElement(using: &secretRNG)! })
            let line = "key \(secret) set"
            if redactMatchedStrings(line).contains(where: { $0.0 == .apiKey && $0.1 == secret }) { found += 1 }
        }
        check(Double(found) / Double(trials) >= 0.95, "#96: random \(name) secrets detected ≥ 95% (\(found)/\(trials))")
        print("#96: random \(name) secret recall \(found)/\(trials)")
    }
    // Word prefixes (camelCase or separated) in front of 24 random characters.
    for prefix in ["prodApiToken", "stagingSecretKey_", "LiveWebhookSigning-", "myCompanyServiceAccountToken", "MY_COMPANY_API_KEY_", "x-acme-signing-secret-", "acme.prod."] {
        var found = 0
        let trials = 2000
        for _ in 0..<trials {
            let secret = prefix + String((0..<24).map { _ in alphanumeric.randomElement(using: &secretRNG)! })
            let line = "key \(secret) set"
            if redactMatchedStrings(line).contains(where: { $0.0 == .apiKey && $0.1.count >= 24 }) { found += 1 }
        }
        check(Double(found) / Double(trials) >= 0.95, "#96: '\(prefix)' + 24 random detected ≥ 95% (\(found)/\(trials))")
        print("#96: '\(prefix)' + 24 random recall \(found)/\(trials)")
    }
    check(SensitiveTextRules.isLuhnValid("4242424242424242"), "#96: Luhn accepts test card")
    check(!SensitiveTextRules.isLuhnValid("4242424242424241"), "#96: Luhn rejects off-by-one card")
    check(SensitiveTextRules.isIBANValid("GB82WEST12345698765432"), "#96: mod-97 accepts sample IBAN")
    check(!SensitiveTextRules.isIBANValid("GB82WEST12345698765433"), "#96: mod-97 rejects altered IBAN")

    let prose = redactProseLines.joined(separator: " ")
    let proseMatches = SensitiveTextRules.matches(in: prose)
    check(proseMatches.isEmpty, "#96: prose with dates, prices and versions yields zero matches (got \(proseMatches.map(\.kind)))")

    // Final-review gaps: values after `,`/`.` with no digit before, phones followed by another
    // number, `label:VALUE` without a space, and hex secrets after a label or `Bearer`.
    let hexSecret = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
    let hexKey = "3f2b8c1e9a7d4f6b0c5e8a2d1f9b7c3e"
    checkRedactRuleTable([
        ("Jane Doe,ops@example.com,4242424242424242,12/28", [(.email, "ops@example.com"), (.cardNumber, "4242424242424242")]),
        ("Telp.0812-3456-7890", [(.phoneNumber, "0812-3456-7890")]),
        ("Jane Doe,0812-3456-7890,Jakarta", [(.phoneNumber, "0812-3456-7890")]),
        ("Jane Doe,+62 812-3456-7890,Jakarta", [(.phoneNumber, "+62 812-3456-7890")]),
        ("+62 812 3456 7890 12950", [(.phoneNumber, "+62 812 3456 7890")]),
        ("+44 20 7946 0958 2026", [(.phoneNumber, "+44 20 7946 0958")]),
        ("IBAN:DE89370400440532013000", [(.iban, "DE89370400440532013000")]),
        ("IBAN:GB82 WEST 1234 5698 7654 32", [(.iban, "GB82 WEST 1234 5698 7654 32")]),
        ("Rek.DE89 3704 0044 0532 0130 00", [(.iban, "DE89 3704 0044 0532 0130 00")]),
        ("key:AKIAIOSFODNN7EXAMPLE", [(.apiKey, "AKIAIOSFODNN7EXAMPLE")]),
        ("aws_access_key_id:AKIAIOSFODNN7EXAMPLE", [(.apiKey, "AKIAIOSFODNN7EXAMPLE")]),
        ("SESSION_SECRET=\(hexSecret)", [(.apiKey, hexSecret)]),
        ("DD_API_KEY=\(hexKey)", [(.apiKey, hexKey)]),
        ("api_key: \(hexKey)", [(.apiKey, hexKey)]),
        ("Authorization: Bearer \(hexSecret)", [(.apiKey, hexSecret)]),
        ("commit \(hexSecret.prefix(40)) merged", []),
        ("Price 1,4242 units", []),
    ], "final-review gaps")
}

/// A line of text to render: `prefix` in body font, then optional `sample` in mono font.
private struct RedactFixtureRow {
    var x: CGFloat
    var prefix: String
    var sample: String?
}

/// Renders rows with CoreText on white, one row per line. Returns the image and, for rows that
/// have a sample, the sample's ink bounds in top-left pixel coordinates (in row order).
private func renderRedactFixture(size: CGSize, fontSize: CGFloat, rows: [[RedactFixtureRow]]) -> (CGImage, [CGRect]) {
    let context = CGContext(
        data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(origin: .zero, size: size))
    let black = CGColor(gray: 0, alpha: 1)
    let bodyFont = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
    let monoFont = CTFontCreateWithName("Menlo" as CFString, fontSize, nil)
    let lineHeight = (fontSize * 1.6).rounded()
    var baselineFromTop = fontSize * 2

    /// Draws and returns (advance width, ink rect in top-left space).
    func draw(_ string: String, font: CTFont, x: CGFloat) -> (CGFloat, CGRect) {
        let attributed = NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): black,
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        context.textPosition = .zero
        let ink = CTLineGetImageBounds(line, context)
        context.textPosition = CGPoint(x: x, y: size.height - baselineFromTop)
        CTLineDraw(line, context)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        return (width, CGRect(x: x + ink.minX, y: baselineFromTop - ink.maxY, width: ink.width, height: ink.height))
    }

    var sampleInk: [CGRect] = []
    for row in rows {
        for item in row {
            let (prefixWidth, _) = draw(item.prefix, font: bodyFont, x: item.x)
            if let sample = item.sample {
                // Emails show in proportional UI fonts; keys, cards and IBANs often in mono.
                let font = sample.contains("@") ? bodyFont : monoFont
                sampleInk.append(draw(sample, font: font, x: item.x + prefixWidth + fontSize * 0.5).1)
            }
        }
        baselineFromTop += lineHeight
    }
    return (context.makeImage()!, sampleInk)
}

/// Every sample has a same-kind region that covers its ink (padding included) without spanning the line.
private func checkRedactRegions(_ regions: [SensitiveRegion], sampleInk: [CGRect], context: String) {
    for (sample, ink) in zip(redactSamples, sampleInk) {
        let hits = regions.filter { $0.kind == sample.kind && $0.rect.intersects(ink) }
        check(!hits.isEmpty, "#96 \(context): \(sample.kind) region overlaps drawn text (regions: \(regions.map(\.kind)))")
        guard let hit = hits.first else { continue }
        check(hit.rect.contains(ink.integral), "#96 \(context): \(sample.kind) rect \(hit.rect) covers the ink \(ink.integral)")
        // Each side stays within one ink height of the ink (Vision's line box + padding; caps and
        // digits have short ink, so the bound is per-side ink height, not the full line).
        let tight = ink.insetBy(dx: -ink.height, dy: -ink.height)
        check(tight.contains(hit.rect),
              "#96 \(context): \(sample.kind) rect \(hit.rect) hugs the sample ink \(ink.integral) (bound \(tight.integral))")
    }
    check(regions.count == redactSamples.count, "#96 \(context): no extra regions (got \(regions.count): \(regions.map(\.kind)))")
}

/// Screen-like canvas: long prose rows in two columns, samples spread over the canvas,
/// including ones straddling the 2×2 tile seams of a 5K image.
private func denseRedactRows(size: CGSize, fontSize: CGFloat) -> [[RedactFixtureRow]] {
    let rowCount = Int((size.height - fontSize * 4) / (fontSize * 1.6).rounded())
    let sampleRows: [(row: Int, x: CGFloat)] = [
        (2, 80),
        (rowCount / 4, size.width / 2 - 260),
        (rowCount / 2, 80),
        (rowCount / 2 + 1, size.width / 2 - 200),
        (rowCount - 3, size.width * 0.7),
    ]
    let prose = redactProseLines
    return (0..<rowCount).map { row in
        if let index = sampleRows.firstIndex(where: { $0.row == row }) {
            let sample = redactSamples[index]
            return [RedactFixtureRow(x: sampleRows[index].x, prefix: sample.label, sample: sample.text)]
        }
        return [
            RedactFixtureRow(x: 80, prefix: prose[row % prose.count]),
            RedactFixtureRow(x: size.width / 2 + 400, prefix: prose[(row + 1) % prose.count]),
        ]
    }
}

private func testSensitiveRegionDetectorIssue96() async throws {
    let simpleRows = redactSamples.map { [RedactFixtureRow(x: 72, prefix: $0.label, sample: $0.text)] }
    let (image, ink) = renderRedactFixture(size: CGSize(width: 2000, height: 1000), fontSize: 36, rows: simpleRows)
    var clock = ContinuousClock.now
    let regions = try await SensitiveRegionDetector.regions(in: image)
    print("#96: samples fixture 2000x1000 detected \(regions.count) regions in \(ContinuousClock.now - clock) (first call in process; a newly built binary also pays a one-time Vision model compile)")
    checkRedactRegions(regions, sampleInk: ink, context: "samples fixture")

    let proseRows = redactProseLines.map { [RedactFixtureRow(x: 56, prefix: $0)] }
    let (proseImage, _) = renderRedactFixture(size: CGSize(width: 2000, height: 1000), fontSize: 28, rows: proseRows)
    let proseRegions = try await SensitiveRegionDetector.regions(in: proseImage)
    check(proseRegions.isEmpty, "#96: prose image yields zero regions (got \(proseRegions.map(\.kind)))")

    check(SensitiveRegionDetector.tiles(for: CGSize(width: 2560, height: 1600)).count == 1, "#96: 2560x1600 is not tiled")
    check(SensitiveRegionDetector.tiles(for: CGSize(width: 3456, height: 2234)).count == 4, "#96: 3456x2234 splits into 2×2 tiles")
    check(SensitiveRegionDetector.tiles(for: CGSize(width: 3840, height: 2160)).count == 4, "#96: 4K splits into 2×2 tiles")

    // MacBook Pro full-screen captures with small (20 px) text, plus prose-only controls.
    for retinaSize in [CGSize(width: 3456, height: 2234), CGSize(width: 3024, height: 1964)] {
        let name = "\(Int(retinaSize.width))x\(Int(retinaSize.height)) 20 px"
        let (retina, retinaInk) = renderRedactFixture(size: retinaSize, fontSize: 20, rows: denseRedactRows(size: retinaSize, fontSize: 20))
        clock = ContinuousClock.now
        let retinaRegions = try await SensitiveRegionDetector.regions(in: retina)
        print("#96: dense \(name) detection: \(retinaRegions.count) regions in \(ContinuousClock.now - clock)")
        checkRedactRegions(retinaRegions, sampleInk: retinaInk, context: "dense \(name)")

        let proseOnly = (0..<Int(retinaSize.height / 32)).map { row in
            [RedactFixtureRow(x: 80, prefix: redactProseLines[row % redactProseLines.count]),
             RedactFixtureRow(x: retinaSize.width / 2 + 200, prefix: redactProseLines[(row + 2) % redactProseLines.count])]
        }
        let (proseControl, _) = renderRedactFixture(size: retinaSize, fontSize: 20, rows: proseOnly)
        let controlRegions = try await SensitiveRegionDetector.regions(in: proseControl)
        check(controlRegions.isEmpty, "#96: \(name) prose-only control yields zero regions (got \(controlRegions.map(\.kind)))")
    }
    let fiveKTiles = SensitiveRegionDetector.tiles(for: CGSize(width: 5120, height: 2880))
    check(fiveKTiles.count == 4, "#96: 5K splits into 2×2 tiles (got \(fiveKTiles.count))")
    check(fiveKTiles.reduce(CGRect.null) { $0.union($1) } == CGRect(x: 0, y: 0, width: 5120, height: 2880), "#96: tiles cover the 5K image")

    // Dense 13 pt @2x (26 px) text, the case where untiled 5K OCR returns nothing.
    let dense5KSize = CGSize(width: 5120, height: 2880)
    let (dense5K, dense5KInk) = renderRedactFixture(size: dense5KSize, fontSize: 26, rows: denseRedactRows(size: dense5KSize, fontSize: 26))
    clock = ContinuousClock.now
    let dense5KRegions = try await SensitiveRegionDetector.regions(in: dense5K)
    let elapsed = ContinuousClock.now - clock
    print("#96: dense 26 px 5K (5120x2880) detection: \(dense5KRegions.count) regions in \(elapsed)")
    check(elapsed < .seconds(1), "#96: dense 5K detection finishes < 1 s (took \(elapsed))")
    checkRedactRegions(dense5KRegions, sampleInk: dense5KInk, context: "dense 5K")

    let dense6KSize = CGSize(width: 6016, height: 3384)
    let (dense6K, dense6KInk) = renderRedactFixture(size: dense6KSize, fontSize: 26, rows: denseRedactRows(size: dense6KSize, fontSize: 26))
    clock = ContinuousClock.now
    let dense6KRegions = try await SensitiveRegionDetector.regions(in: dense6K)
    print("#96: dense 26 px 6K (6016x3384) detection: \(dense6KRegions.count) regions in \(ContinuousClock.now - clock)")
    checkRedactRegions(dense6KRegions, sampleInk: dense6KInk, context: "dense 6K")

    // A scan queued behind scans that hold every tile permit cancels at once.
    let holders = (0..<6).map { _ in Task { try await SensitiveRegionDetector.regions(in: dense6K) } }
    try await Task.sleep(for: .milliseconds(30))
    let queued = Task { try await SensitiveRegionDetector.regions(in: dense6K) }
    try await Task.sleep(for: .milliseconds(30))
    let cancelClock = ContinuousClock.now
    queued.cancel()
    let queuedResult = await queued.result
    let queuedCancelLatency = ContinuousClock.now - cancelClock
    print("#96: queued scan cancel latency with all permits held: \(queuedCancelLatency)")
    if case .failure(let error) = queuedResult {
        check(error is CancellationError, "#96: queued scan throws CancellationError (got \(error))")
    } else {
        check(false, "#96: queued scan should be cancelled")
    }
    check(queuedCancelLatency < .milliseconds(300), "#96: queued scan cancels in < 0.3 s (took \(queuedCancelLatency))")
    for holder in holders { holder.cancel() }
    for holder in holders { _ = await holder.result }

    // Three scans at once share the process-wide tile gate and all complete.
    async let scanA = SensitiveRegionDetector.regions(in: dense5K)
    async let scanB = SensitiveRegionDetector.regions(in: dense5K)
    async let scanC = SensitiveRegionDetector.regions(in: image)
    let concurrentCounts = try await [scanA.count, scanB.count, scanC.count]
    check(concurrentCounts == [5, 5, 5], "#96: concurrent scans all complete (got \(concurrentCounts))")

    // Cancellation before start and ~20 ms into a 5K run both surface as CancellationError.
    for delay in [Duration.zero, .milliseconds(20)] {
        let task = Task { try await SensitiveRegionDetector.regions(in: dense5K) }
        if delay > .zero { try await Task.sleep(for: delay) }
        task.cancel()
        do {
            _ = try await task.value
            check(false, "#96: detection cancelled after \(delay) should throw")
        } catch {
            check(error is CancellationError, "#96: detection cancelled after \(delay) throws CancellationError (got \(error))")
        }
    }
}

// MARK: - #104 review: warm-up can't hang stop, countdown cancel is immediate, file named at the real start

private final class StubCountdown: RecordingCountdownRunning {
    private var continuation: CheckedContinuation<Bool, Never>?
    var isRunning: Bool { continuation != nil }

    func run(seconds: Int, centeredIn targetRectAppKit: CGRect, onTick: @escaping (Int) -> Void) async -> Bool {
        onTick(seconds)
        return await withCheckedContinuation { continuation = $0 }
    }

    func cancel() { finish(false) }

    func finish(_ completed: Bool) {
        let pending = continuation
        continuation = nil
        pending?.resume(returning: completed)
    }
}

private final class WarmUpStubSession: RecordingSession {
    var prepareCount = 0
    var outputURLs: [URL] = []
    var startCount = 0
    var discardEntered = false
    let hangOnDiscard: Bool

    init(hangOnDiscard: Bool) {
        self.hangOnDiscard = hangOnDiscard
    }

    func prepare() { prepareCount += 1 }
    func setOutputURL(_ url: URL) { outputURLs.append(url) }
    func start() async throws { startCount += 1 }
    func stop() async -> RecordingSessionStopResult {
        RecordingSessionStopResult(timing: .init(firstVideoFramePTS: nil, fallbackStartHostTime: nil, lastVideoFramePTS: nil, recordedDuration: nil))
    }
    func discard() async {
        discardEntered = true
        // Simulates a warm-up whose startCapture() never returns: stop never finishes.
        if hangOnDiscard {
            try? await Task.sleep(for: .seconds(3600))
        }
    }
}

private func testWarmUpIssue104Review() async throws {
    print("Running testWarmUpIssue104Review...")

    // 1. stop() waits for a hung warm-up start at most the timeout, and the warm-up stops the stream itself
    //    if its start ever returns after stop.
    do {
        let hung = Task<Void, Error> { try await Task.sleep(for: .seconds(3600)) }
        let clock = ContinuousClock()
        let began = clock.now
        await ScreenRecordingSession.waitForWarmUp(hung, atMost: .milliseconds(150))
        let waited = began.duration(to: clock.now)
        check(waited < .seconds(2), "#104: stop's wait on a hung warm-up is bounded (waited \(waited))")
        hung.cancel()

        let quick = Task<Void, Error> {}
        let quickBegan = clock.now
        await ScreenRecordingSession.waitForWarmUp(quick, atMost: .seconds(5))
        check(quickBegan.duration(to: clock.now) < .seconds(1), "#104: a finished warm-up doesn't wait for the timeout")

        var stopped = 0
        var stopping = false
        let startGate = AsyncStream<Void>.makeStream()
        let warm = Task {
            try await ScreenRecordingSession.warmUp(
                startCapture: { for await _ in startGate.stream { break } },
                stopCapture: { stopped += 1 },
                isStopping: { stopping }
            )
        }
        stopping = true            // stop() ran while startCapture() was still in flight
        startGate.continuation.yield()
        try await warm.value
        check(stopped == 1, "#104: a warm-up whose start returns after stop() stops the stream (stopped \(stopped))")
    }

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-warmup-test-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    func makeDeps(countdown: StubCountdown, sessions: @escaping () -> WarmUpStubSession, madeURLs: @escaping (URL) -> Void) -> RecordingCoordinator.Dependencies {
        var deps = RecordingCoordinator.Dependencies(
            hasScreenPermission: { true },
            requestScreenPermission: {},
            selectTarget: { mode in makeStubTarget(mode: mode) },
            recordSystemAudio: { false },
            recordMicrophone: { false },
            requestMicrophoneAccess: { false },
            countdownDuration: { .three },
            recordingFrameRate: { .fps30 },
            showCaptureNotification: { false },
            prepareSaveFolder: { tempDir },
            makeSession: { _, outputURL, _, _, _, _ in
                madeURLs(outputURL)
                return sessions()
            },
            startEventMonitor: { _, _, _ in .init(stop: {}, isKeyTimingEnabled: { false }) },
            postNotification: { _, _ in }
        )
        deps.makeCountdown = { countdown }
        return deps
    }

    // 2. Esc on the countdown: idle at once even though the warm-up's stop hangs; a new take can start.
    do {
        let countdown = StubCountdown()
        var created: [WarmUpStubSession] = []
        let deps = makeDeps(countdown: countdown, sessions: {
            let session = WarmUpStubSession(hangOnDiscard: created.isEmpty)
            created.append(session)
            return session
        }, madeURLs: { _ in })
        let coordinator = RecordingCoordinator(dependencies: deps)
        let first = Task { await coordinator.start(.screen) }
        while !countdown.isRunning { await Task.yield() }
        check(created.count == 1 && created[0].prepareCount == 1, "#104: the session warms up when the countdown begins")
        countdown.cancel()          // Esc on the panel
        await first.value
        check(coordinator.state == .idle, "#104: countdown cancel returns to idle without waiting for the warm-up stop (state \(coordinator.state))")
        for _ in 0..<50 where !created[0].discardEntered { await Task.yield() }
        check(created[0].discardEntered, "#104: the cancelled warm-up is discarded in the background")

        let second = Task { await coordinator.start(.screen) }
        while !countdown.isRunning { await Task.yield() }
        check(created.count == 2, "#104: a new take starts right after cancelling, while the old warm-up still stops")
        await coordinator.stop()
        await second.value
        check(coordinator.state == .idle, "#104: stop during the countdown returns to idle")
    }

    // 3. The file is named when the countdown ends, not when it began.
    do {
        let countdown = StubCountdown()
        let session = WarmUpStubSession(hangOnDiscard: false)
        var warmURL: URL?
        let deps = makeDeps(countdown: countdown, sessions: { session }, madeURLs: { warmURL = $0 })
        let coordinator = RecordingCoordinator(dependencies: deps)
        let task = Task { await coordinator.start(.screen) }
        while !countdown.isRunning { await Task.yield() }
        try await Task.sleep(for: .milliseconds(1100))   // file names have one-second resolution
        countdown.finish(true)
        while session.startCount == 0 { await Task.yield() }
        await task.value
        check(session.outputURLs.count == 1, "#104: the warm session gets its file URL at the countdown's end")
        if let warmURL, let finalURL = session.outputURLs.first {
            check(finalURL != warmURL, "#104: the take's file name carries the countdown-end time (\(finalURL.lastPathComponent) vs \(warmURL.lastPathComponent))")
        }
        await coordinator.stop()
    }
}

// MARK: - Recording chrome polish (#104): key-aware shortcut copy, size pill vs menu bar, countdown hint, HUD

private func testRecordingChromeIssue104(screenshotDir: URL?) throws {
    print("Running testRecordingChromeIssue104...")

    // 1. Size pill stays inside the visible frame (below a 37 pt menu bar) for every selection top near the top edge.
    do {
        let frame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 863)
        let pillSize = CGSize(width: 92, height: 22)
        var overlapsWithFullFrame = false
        for top in stride(from: 700.0, through: 900.0, by: 4.0) {
            let selection = CGRect(x: 300, y: 300, width: 600, height: top - 300)
            let origin = RecordingAreaGeometry.sizePillOrigin(pillSize: pillSize, selection: selection, in: visible)
            let pill = CGRect(origin: origin, size: pillSize)
            check(pill.maxY <= visible.maxY && visible.contains(pill), "#104: size pill stays under the menu bar (selection top \(top), pill \(pill))")
            if pill.minY < selection.maxY {
                check(selection.contains(pill), "#104: pill moved inside the selection when there's no room above (top \(top))")
                check(pill.maxX <= selection.maxX - 6, "#104: pill inside the selection keeps 6 pt off the right border (top \(top))")
            }
            let old = RecordingAreaGeometry.sizePillOrigin(pillSize: pillSize, selection: selection, in: frame)
            if old.y + pillSize.height > visible.maxY { overlapsWithFullFrame = true }
        }
        check(overlapsWithFullFrame, "#104: clamping to the full screen frame put the pill on the menu bar (bug reproduced)")

        let roomy = CGRect(x: 300, y: 200, width: 600, height: 400)
        let above = RecordingAreaGeometry.sizePillOrigin(pillSize: pillSize, selection: roomy, in: visible)
        checkApprox(Double(above.y), Double(roomy.maxY) + 12, "#104: pill still sits above the selection when there's room")
    }

    // 2. Shortcut copy only promises Esc/Return while the panel is key.
    check(RecordingToolbarState().isKeyboardFocused, "#104: toolbar state defaults to keyboard-focused copy")
    check(RecordingCountdownView.hintText(isKeyboardFocused: true).contains("Return")
          && RecordingCountdownView.hintText(isKeyboardFocused: true).contains("Esc"), "#104: key countdown hint names Return and Esc")
    check(!RecordingCountdownView.hintText(isKeyboardFocused: false).contains("Return")
          && !RecordingCountdownView.hintText(isKeyboardFocused: false).contains("Esc"), "#104: non-key countdown hint names no keys")

    // 3. Panels report key changes (becomeKey/resignKey are AppKit callbacks; called directly here, never shown).
    do {
        _ = NSApplication.shared
        var toolbarEvents: [Bool] = []
        let toolbarPanel = RecordingToolbarPanel(contentRect: CGRect(x: 0, y: 0, width: 10, height: 10),
                                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        toolbarPanel.onKeyChange = { toolbarEvents.append($0) }
        toolbarPanel.becomeKey()
        toolbarPanel.resignKey()
        check(toolbarEvents == [true, false], "#104: toolbar panel reports become/resign key (got \(toolbarEvents))")

        let model = RecordingCountdownModel(remaining: 3, total: 3)
        let countdownPanel = CountdownPanel(contentRect: CGRect(x: 0, y: 0, width: 10, height: 10),
                                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        countdownPanel.onKeyChange = { model.isKeyboardFocused = $0 }
        check(!model.isKeyboardFocused, "#104: countdown model starts not key")
        countdownPanel.becomeKey()
        check(model.isKeyboardFocused, "#104: countdown model follows panel key status")
        countdownPanel.resignKey()
        check(!model.isKeyboardFocused, "#104: countdown model drops key copy when the panel resigns key")
    }

    // 4. Mic cold start: the stream warms up during the countdown, and its frames never set the take's
    //    first-frame time; the take starts at the first frame after the file is attached.
    do {
        let bridge = ScreenRecordingSessionBridge(onUnexpectedFailure: { _ in })
        bridge.holdFramesUntilArmed()
        bridge.handleVideoFrame(ptsSeconds: 100.0)
        bridge.handleVideoFrame(ptsSeconds: 101.5)
        var timing = bridge.currentTiming(recordedDuration: nil)
        check(timing.firstVideoFramePTS == nil && timing.lastVideoFramePTS == nil, "#104: warm-up frames are not part of the take")
        bridge.armFrames(atHostTime: 103.0)
        bridge.handleVideoFrame(ptsSeconds: 102.9)
        bridge.handleRecordingDidStart(segment: 0)
        check(bridge.hasStarted && bridge.currentSegmentIsLive, "#104: attaching the output to the warm stream makes the take live")
        bridge.handleVideoFrame(ptsSeconds: 103.2)
        bridge.handleVideoFrame(ptsSeconds: 104.0)
        timing = bridge.currentTiming(recordedDuration: nil)
        check(timing.firstVideoFramePTS == 103.2, "#104: first frame after arming starts the take (got \(String(describing: timing.firstVideoFramePTS)))")
        check(timing.lastVideoFramePTS == 104.0, "#104: later frames extend the take")

        let cold = ScreenRecordingSessionBridge(onUnexpectedFailure: { _ in })
        cold.handleVideoFrame(ptsSeconds: 50.0)
        check(cold.currentTiming(recordedDuration: nil).firstVideoFramePTS == 50.0, "#104: without a warm-up, frames count as before")
    }

    // 5. Restart symbol exists on this system (SF Symbols 6, macOS 15+).
    check(NSImage(systemSymbolName: "arrow.trianglehead.counterclockwise", accessibilityDescription: nil) != nil,
          "#104: restart SF Symbol exists")

    guard let screenshotDir else { return }
    try FileManager.default.createDirectory(at: screenshotDir, withIntermediateDirectories: true)

    for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
        let isDark = suffix == "dark"
        let backdrop = LinearGradient(
            colors: isDark
                ? [Color(red: 0.12, green: 0.15, blue: 0.22), Color(red: 0.18, green: 0.16, blue: 0.28)]
                : [Color(red: 0.78, green: 0.85, blue: 0.94), Color(red: 0.88, green: 0.84, blue: 0.93)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )

        let toolbar = ZStack {
            backdrop
            RecordingToolbarView(state: RecordingToolbarState(mode: .area, isMicrophoneEnabled: true, microphoneLevel: 0.4))
                .environment(\.recordingSurfaceUsesMaterial, true)
                .shadow(color: .black.opacity(0.22), radius: 14, y: 5)
        }
        try renderOffscreenView(toolbar, size: CGSize(width: 740, height: 104), appearance: appearance,
                                to: screenshotDir.appending(path: "toolbar-\(suffix).png"))

        // Countdown over half white document / half dark photo, so the hint is checked on both.
        for (isKey, name) in [(true, "countdown"), (false, "countdown-not-key")] {
            let countdown = ZStack {
                HStack(spacing: 0) {
                    Color.white.overlay {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Quarterly report").font(.title3.bold()).foregroundStyle(.black)
                            ForEach(0..<9, id: \.self) { _ in
                                RoundedRectangle(cornerRadius: 3).fill(Color.black.opacity(0.18)).frame(height: 8)
                            }
                        }
                        .padding(18)
                    }
                    LinearGradient(colors: [Color(red: 0.05, green: 0.07, blue: 0.12), Color(red: 0.32, green: 0.22, blue: 0.14)],
                                   startPoint: .top, endPoint: .bottom)
                }
                RecordingCountdownView(remaining: 2, total: 3, ringProgress: 0.6, isKeyboardFocused: isKey)
                    .environment(\.recordingSurfaceUsesMaterial, true)
                    .shadow(color: .black.opacity(0.24), radius: 16, y: 6)
            }
            try renderOffscreenView(countdown, size: CGSize(width: 460, height: 280), appearance: appearance,
                                    to: screenshotDir.appending(path: "\(name)-\(suffix).png"))
        }

        let hud = ZStack {
            backdrop
            RecordingHUDView(status: .recording, elapsedTime: "0:42", stopShortcut: "⌥⇧X", hideShortcut: "⌥⇧H")
                .environment(\.recordingSurfaceUsesMaterial, true)
                .shadow(color: .black.opacity(0.22), radius: 14, y: 5)
        }
        try renderOffscreenView(hud, size: CGSize(width: 440, height: 90), appearance: appearance,
                                to: screenshotDir.appending(path: "hud-\(suffix).png"))

        // Selection touching the top of the screen: pill moves inside it, under the menu bar.
        try renderOffscreenAreaSelection(
            size: CGSize(width: 820, height: 500),
            appearance: appearance,
            selection: CGRect(x: 150, y: 150, width: 520, height: 350),
            menuBarHeight: 28,
            to: screenshotDir.appending(path: "area-top-edge-\(suffix).png")
        )
    }
}

// MARK: - #106 review: MP4 colors match the pre-#106 BGRA path for every master color tagging

private let colorTags709: [String: String] = [
    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
]
/// Display P3 (P3 primaries, sRGB transfer), as recorded from a wide-gamut display.
private let colorTagsP3: [String: String] = [
    AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
    AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
]
private let colorTagsSRGBTransfer: [String: String] = [
    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
    AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
]

/// The pre-#106 export path shape: BGRA decode, BGRA composite, VideoToolbox does RGB→YCbCr.
/// Shares the compositor's color handling, so since #116 it is the BT.709-correct BGRA path.
nonisolated private final class LegacyBGRAVideoCompositor: RecordingVideoCompositor, @unchecked Sendable {
    override class var sourcePixelFormat: OSType { kCVPixelFormatType_32BGRA }
}

/// Mean abs per-channel difference (0-255) and share of channel samples off by more than 8.
private func colorDifference(_ a: CGImage, _ b: CGImage) -> (mean: Double, over8: Double)? {
    guard a.width == b.width, a.height == b.height else { return nil }
    let w = a.width, h = a.height
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    func pixels(_ image: CGImage) -> [UInt8]? {
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? data : nil
    }
    guard let pa = pixels(a), let pb = pixels(b) else { return nil }
    var total = 0
    var over = 0
    for i in 0..<pa.count where i % 4 != 3 {
        let d = abs(Int(pa[i]) - Int(pb[i]))
        total += d
        if d > 8 { over += 1 }
    }
    let samples = Double(w * h * 3)
    return (Double(total) / samples, Double(over) / samples)
}

private func testExportColorsMatchLegacyPathIssue106() async throws {
    print("Running testExportColorsMatchLegacyPathIssue106...")
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-106-color-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    func frameImages(_ url: URL, composition: AVVideoComposition? = nil, times: [Double]) async throws -> [CGImage] {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        gen.videoComposition = composition
        var images: [CGImage] = []
        for t in times {
            images.append(try await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image)
        }
        return images
    }
    func gifFrames(_ url: URL, indices: [Int]) -> [CGImage] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return [] }
        return indices.compactMap { CGImageSourceCreateImageAtIndex(source, $0, nil) }
    }
    func worst(_ a: [CGImage], _ b: [CGImage], _ label: String) -> (mean: Double, over8: Double) {
        check(a.count == b.count && !a.isEmpty, "#106 color [\(label)]: comparable frame sets (\(a.count) vs \(b.count))")
        var result = (mean: 0.0, over8: 0.0)
        for (x, y) in zip(a, b) {
            guard let d = colorDifference(x, y) else {
                check(false, "#106 color [\(label)]: same-size frames")
                continue
            }
            result = (max(result.mean, d.mean), max(result.over8, d.over8))
        }
        return result
    }

    let width = 1280, height = 800, fps = 30, duration = 2.0
    let times = [0.2, 1.0, 1.8]
    let cases: [(String, [String: String], Bool)] = [
        ("BT.709", colorTags709, false),
        ("Display P3", colorTagsP3, false),
        ("sRGB transfer", colorTagsSRGBTransfer, false),
        ("Display P3 color bars", colorTagsP3, true),
        ("BT.709 color bars", colorTags709, true),
    ]
    for (name, tags, bars) in cases {
        let master = tempDir.appending(path: "Design review \(name).mp4")
        try await generateSyntheticMP4(
            at: master, width: width, height: height, fps: fps, frameCount: Int(duration) * fps,
            renderWorkspacePattern: true, colorProperties: tags, renderColorBars: bars
        )
        var samples: [RecordingEventLog.CursorSample] = []
        for t in stride(from: 0.0, through: duration, by: 0.1) {
            samples.append(.init(t: t, x: 200 + t * 80, y: 150 + t * 40, inside: true))
        }
        let log = makeTestLog(width: width, height: height, duration: duration, fps: fps, cursorSamples: samples)
        try RecordingEventLogWriter.write(log, to: RecordingFileNaming.eventsSidecarURL(for: master))

        var framed = RecordingExportConfig.default
        framed.frameStyle = .framedDefault
        for (styleName, config) in [("plain", RecordingExportConfig.default), ("framed", framed)] {
            let label = "\(name) \(styleName)"

            // MP4: new 4:2:0-output compositor vs the pre-#106 BGRA path.
            let legacyURL = tempDir.appending(path: "\(label) legacy.mp4")
            let newURL = tempDir.appending(path: "\(label) new.mp4")
            _ = try await RecordingExporter.export(
                masterVideoURL: master, outputURL: legacyURL, config: config,
                compositor: LegacyBGRAVideoCompositor.self
            )
            _ = try await RecordingExporter.export(masterVideoURL: master, outputURL: newURL, config: config)
            let mp4 = worst(try await frameImages(legacyURL, times: times), try await frameImages(newURL, times: times), label)
            print(String(format: "  [%@] MP4 vs legacy BGRA path: mean abs diff %.2f/255, %.2f%% of samples off by >8", label, mp4.mean, mp4.over8 * 100))
            check(mp4.mean <= 1.8, "#106 color [\(label)]: MP4 mean abs diff vs legacy BGRA path <= 1.8 (got \(mp4.mean))")
            check(mp4.over8 <= 0.025, "#106 color [\(label)]: MP4 <= 2.5% of samples off by >8 vs legacy BGRA path (got \(mp4.over8))")

            // Preview: the editor's composition (base compositor) vs the legacy BGRA compositor.
            let asset = AVURLAsset(url: master)
            let info = try await RecordingVideoCompositionBuilder.loadVideoInfo(for: asset)
            let plan = RecordingRenderPlan.make(
                eventLog: log, sourceSize: info.naturalSize, duration: info.duration.seconds,
                frameRate: info.frameRate, config: config
            )
            func composition(_ compositor: RecordingVideoCompositor.Type) -> AVVideoComposition {
                RecordingVideoCompositionBuilder.makeVideoComposition(
                    videoTrackID: info.track.trackID, duration: info.duration, renderPlan: plan, compositor: compositor
                )
            }
            let preview = worst(
                try await frameImages(master, composition: composition(LegacyBGRAVideoCompositor.self), times: times),
                try await frameImages(master, composition: composition(RecordingVideoCompositor.self), times: times),
                "\(label) preview"
            )
            print(String(format: "  [%@] preview vs legacy BGRA path: mean abs diff %.2f/255", label, preview.mean))
            check(preview.mean <= 0.5, "#106 color [\(label)]: preview mean abs diff vs legacy BGRA path <= 0.5 (got \(preview.mean))")

            // GIF: default compositor vs the legacy BGRA compositor.
            let legacyGIF = tempDir.appending(path: "\(label) legacy.gif")
            let newGIF = tempDir.appending(path: "\(label) new.gif")
            _ = try await RecordingGIFExporter.export(
                masterVideoURL: master, outputURL: legacyGIF, renderConfig: config,
                compositor: LegacyBGRAVideoCompositor.self
            )
            _ = try await RecordingGIFExporter.export(masterVideoURL: master, outputURL: newGIF, renderConfig: config)
            let gif = worst(gifFrames(legacyGIF, indices: [0, 5, 10]), gifFrames(newGIF, indices: [0, 5, 10]), "\(label) GIF")
            print(String(format: "  [%@] GIF vs legacy BGRA path: mean abs diff %.2f/255", label, gif.mean))
            check(gif.mean <= 0.5, "#106 color [\(label)]: GIF mean abs diff vs legacy BGRA path <= 0.5 (got \(gif.mean))")
        }
    }
}

// MARK: - #116: exports keep the master's colors (master-referenced, not legacy-referenced)

/// Expected output for `master` at `time`: the master frame as AVFoundation displays it, converted to sRGB
/// and composed by `RecordingFrameRenderer` in sRGB. For a plain export this is the master frame itself;
/// for framed/reframed exports it adds the same geometry and frame background.
private func masterReferenceFrame(master: URL, plan: RecordingRenderPlan, at time: Double) async throws -> CGImage {
    let gen = AVAssetImageGenerator(asset: AVURLAsset(url: master))
    gen.requestedTimeToleranceBefore = .zero
    gen.requestedTimeToleranceAfter = .zero
    let frame = try await gen.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
    let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil, width: frame.width, height: frame.height, bitsPerComponent: 8, bytesPerRow: 0,
        space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.draw(frame, in: CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
    let displayed = CIImage(cgImage: ctx.makeImage()!)
    let composed = RecordingFrameRenderer().renderFrame(sourceImage: displayed, at: time, plan: plan)
    let ci = CIContext(options: [.workingColorSpace: sRGB, .outputColorSpace: sRGB, .cacheIntermediates: false])
    return ci.createCGImage(composed, from: CGRect(origin: .zero, size: plan.outputSize), format: .RGBA8, colorSpace: sRGB)!
}

private func testExportColorsMatchMasterIssue116() async throws {
    print("Running testExportColorsMatchMasterIssue116...")
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-116-color-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    func frame(_ url: URL, composition: AVVideoComposition? = nil, at t: Double) async throws -> CGImage {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        gen.videoComposition = composition
        return try await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image
    }
    func report(_ label: String, _ d: (mean: Double, over8: Double)?) -> (mean: Double, over8: Double) {
        guard let d else {
            check(false, "#116 [\(label)]: same-size frames")
            return (.infinity, 1)
        }
        print(String(format: "  [%@] vs master: mean %.2f/255, %.2f%% of samples off by >8", label, d.mean, d.over8 * 100))
        return d
    }

    let width = 1280, height = 800, fps = 30, duration = 2.0
    let times = [0.5, 1.5]
    let fixtures: [(String, [String: String]?, Bool)] = [
        ("BT.709 video range", colorTags709, false),
        ("BT.709 full range", colorTags709, true),
        ("untagged", nil, false),
        ("Display P3", colorTagsP3, false),
        ("BT.709 primaries + sRGB transfer", colorTagsSRGBTransfer, false),
    ]
    var plain = RecordingExportConfig.default
    plain.autoZoomEnabled = false
    var framed = plain
    framed.frameStyle = .framedDefault
    var hevc = plain
    hevc.codec = .hevc
    var reframed = plain
    reframed.aspect = .square1x1
    let exports: [(String, RecordingExportConfig)] = [("MP4", plain), ("framed", framed), ("HEVC", hevc), ("reframed", reframed)]

    for (name, tags, fullRange) in fixtures {
        let master = tempDir.appending(path: "Sprint planning \(name).mp4")
        try await generateSyntheticMP4(
            at: master, width: width, height: height, fps: fps, frameCount: Int(duration) * fps,
            renderWorkspacePattern: true, colorProperties: tags, renderColorBars: true, fullRange: fullRange
        )
        let log = makeTestLog(width: width, height: height, duration: duration, fps: fps)
        try RecordingEventLogWriter.write(log, to: RecordingFileNaming.eventsSidecarURL(for: master))
        let info = try await RecordingVideoCompositionBuilder.loadVideoInfo(for: AVURLAsset(url: master))
        func videoFormat(_ url: URL) async throws -> CMFormatDescription? {
            try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first?.load(.formatDescriptions).first
        }
        let masterFormat = try await videoFormat(master)
        let isFullRange = masterFormat.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) } as? Bool ?? false
        check(isFullRange == fullRange, "#116 [\(name)]: fixture range is \(fullRange ? "full" : "video")")
        let hasTransfer = masterFormat.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_TransferFunction) } != nil
        check(hasTransfer == (tags != nil), "#116 [\(name)]: fixture color tags as requested")
        func plan(_ config: RecordingExportConfig, size: CGSize? = nil) -> RecordingRenderPlan {
            RecordingRenderPlan.make(
                eventLog: log, overrideOutputSize: size, sourceSize: info.naturalSize,
                duration: info.duration.seconds, frameRate: info.frameRate, config: config
            )
        }

        for (exportName, config) in exports {
            let label = "\(name) \(exportName)"
            let url = tempDir.appending(path: "\(label).mp4")
            _ = try await RecordingExporter.export(masterVideoURL: master, outputURL: url, config: config)
            let transfer = try await videoFormat(url).flatMap { CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_TransferFunction) } as? String
            check(transfer == (kCVImageBufferTransferFunction_ITU_R_709_2 as String), "#116 [\(label)]: export is tagged BT.709 transfer (got \(transfer ?? "none"))")
            let p = plan(config)
            var worst = (mean: 0.0, over8: 0.0)
            for t in times {
                let d = report("\(label) @\(t)s", colorDifference(try await frame(url, at: t), try await masterReferenceFrame(master: master, plan: p, at: t)))
                worst = (max(worst.mean, d.mean), max(worst.over8, d.over8))
            }
            check(worst.mean <= 1.5, "#116 [\(label)]: export mean abs diff vs master <= 1.5 (got \(worst.mean))")
            check(worst.over8 <= 0.02, "#116 [\(label)]: export <= 2% of samples off by >8 vs master (got \(worst.over8))")
            try? fm.removeItem(at: url)
        }

        // Editor preview: the base compositor through AVFoundation, as the player shows it.
        let previewPlan = plan(framed)
        let composition = RecordingVideoCompositionBuilder.makeVideoComposition(
            videoTrackID: info.track.trackID, duration: info.duration, renderPlan: previewPlan
        )
        var previewWorst = 0.0
        for t in times {
            let d = report("\(name) preview framed @\(t)s", colorDifference(try await frame(master, composition: composition, at: t), try await masterReferenceFrame(master: master, plan: previewPlan, at: t)))
            previewWorst = max(previewWorst, d.mean)
        }
        check(previewWorst <= 1.5, "#116 [\(name)]: preview mean abs diff vs master <= 1.5 (got \(previewWorst))")

        // GIF: first frame vs the master at t = 0, at the GIF's own size (palette quantization adds noise).
        let gifURL = tempDir.appending(path: "\(name).gif")
        _ = try await RecordingGIFExporter.export(masterVideoURL: master, outputURL: gifURL, renderConfig: plain)
        if let source = CGImageSourceCreateWithURL(gifURL as CFURL, nil),
           let gif = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            let gifPlan = plan(plain, size: CGSize(width: gif.width, height: gif.height))
            let d = report("\(name) GIF", colorDifference(gif, try await masterReferenceFrame(master: master, plan: gifPlan, at: 0)))
            check(d.mean <= 3.0, "#116 [\(name)]: GIF mean abs diff vs master <= 3.0 (got \(d.mean))")
        } else {
            check(false, "#116 [\(name)]: GIF readable")
        }
        try? fm.removeItem(at: gifURL)
    }
}

// MARK: - Issue #106: ~3K 30 s MP4 export speed benchmark + frame comparison

private struct ExportSpeedRow {
    let label: String
    let outputSize: CGSize
    let decodeSeconds: Double
    let decodeRenderSeconds: Double
    let exportSeconds: Double
    let peakMemMB: Double
    let memGrowthMB: Double
    let progressSteps: Int
}

/// Reads every sample from `output` and returns the frame count and wall time.
private func drainReaderOutput(asset: AVAsset, configure: (AVAssetReader) throws -> AVAssetReaderOutput) throws -> (frames: Int, seconds: Double) {
    let reader = try AVAssetReader(asset: asset)
    let output = try configure(reader)
    output.alwaysCopiesSampleData = false
    reader.add(output)
    let start = ContinuousClock.now
    guard reader.startReading() else { throw reader.error ?? NSError(domain: "Bench", code: 1) }
    var frames = 0
    while true {
        let done: Bool = autoreleasepool {
            guard output.copyNextSampleBuffer() != nil else { return true }
            frames += 1
            return false
        }
        if done { break }
    }
    if reader.status == .failed { throw reader.error ?? NSError(domain: "Bench", code: 2) }
    let elapsed = start.duration(to: .now)
    return (frames, Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
}

private func seconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
}

/// Mean absolute per-channel difference (0...255) between two same-size images, drawn into sRGB RGBA8.
private func meanAbsoluteDifference(_ a: CGImage, _ b: CGImage) -> Double? {
    guard a.width == b.width, a.height == b.height else { return nil }
    let w = a.width, h = a.height
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    func pixels(_ image: CGImage) -> [UInt8]? {
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? data : nil
    }
    guard let pa = pixels(a), let pb = pixels(b) else { return nil }
    var total = 0
    for i in stride(from: 0, to: pa.count, by: 4) {
        total += abs(Int(pa[i]) - Int(pb[i])) + abs(Int(pa[i + 1]) - Int(pb[i + 1])) + abs(Int(pa[i + 2]) - Int(pb[i + 2]))
    }
    return Double(total) / Double(w * h * 3)
}

private func benchmarkExportSpeed(
    label: String,
    masterURL: URL,
    outputURL: URL,
    config: RecordingExportConfig,
    duration: Double
) async throws -> ExportSpeedRow {
    let asset = AVURLAsset(url: masterURL)
    let info = try await RecordingVideoCompositionBuilder.loadVideoInfo(for: asset)
    let log = try RecordingEventLog.decodeJSON(Data(contentsOf: RecordingFileNaming.eventsSidecarURL(for: masterURL)))
    let plan = RecordingRenderPlan.make(
        eventLog: log,
        sourceSize: info.naturalSize,
        duration: info.duration.seconds,
        frameRate: info.frameRate,
        config: config
    )

    // Stage 1: decode only (source frames in the compositor's source pixel format).
    let decode = try drainReaderOutput(asset: asset) { _ in
        AVAssetReaderTrackOutput(track: info.track, outputSettings: RecordingVideoCompositor.pixelBufferAttributes(RecordingExporter.videoCompositor.sourcePixelFormat))
    }
    // Stage 2: decode + render/composite through the custom compositor, no encode.
    let composition = RecordingVideoCompositionBuilder.makeVideoComposition(
        videoTrackID: info.track.trackID,
        duration: info.duration,
        renderPlan: plan,
        compositor: RecordingExporter.videoCompositor
    )
    let decodeRender = try drainReaderOutput(asset: asset) { _ in
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: [info.track], videoSettings: RecordingVideoCompositor.pixelBufferAttributes(RecordingExporter.videoCompositor.outputPixelFormat))
        output.videoComposition = composition
        return output
    }

    // Stage 3: full export (decode + render + encode + mux), with memory + progress sampling.
    let startMem = currentPhysicalFootprintMB()
    let samples = Mutex<[(Double, Double)]>([(0.0, startMem)])
    let progressSteps = Mutex<Int>(0)
    let exportStart = ContinuousClock.now
    let result = try await RecordingExporter.export(
        masterVideoURL: masterURL,
        outputURL: outputURL,
        config: config
    ) { progress in
        progressSteps.withLock { $0 += 1 }
        samples.withLock { list in
            if progress - (list.last?.0 ?? -1) >= 0.1 {
                list.append((progress, currentPhysicalFootprintMB()))
            }
        }
    }
    let exportSeconds = seconds(exportStart.duration(to: .now))
    let all = samples.withLock { $0 } + [(1.0, currentPhysicalFootprintMB())]
    let mid = all.filter { $0.0 >= 0.2 && $0.0 <= 0.95 }.map(\.1)
    let peak = all.map(\.1).max() ?? 0
    let growth = (mid.last ?? 0) - (mid.first ?? 0)

    check(decode.frames > 0 && decodeRender.frames > 0, "#106 [\(label)]: stage readers produced frames")
    check(result.outputSize == plan.outputSize, "#106 [\(label)]: export output size matches plan")
    let outDuration = try await AVURLAsset(url: result.outputURL).load(.duration).seconds
    checkApprox(outDuration, duration, tolerance: 0.25, "#106 [\(label)]: output duration matches source")

    return ExportSpeedRow(
        label: label,
        outputSize: plan.outputSize,
        decodeSeconds: decode.seconds,
        decodeRenderSeconds: decodeRender.seconds,
        exportSeconds: exportSeconds,
        peakMemMB: peak,
        memGrowthMB: growth,
        progressSteps: progressSteps.withLock { $0 }
    )
}

/// Compares exported frames against a reference render of the same frame: the source frame decoded to
/// BGRA, composed by `RecordingFrameRenderer`, and rendered through a fresh sRGB `CIContext` (the
/// pre-#106 compositor path). Both sides go through the same image generator, so only render
/// differences plus encode loss remain.
private func compareExportedFrames(
    masterURL: URL,
    exportedURL: URL,
    config: RecordingExportConfig,
    times: [Double]
) async throws -> [Double] {
    let asset = AVURLAsset(url: masterURL)
    let info = try await RecordingVideoCompositionBuilder.loadVideoInfo(for: asset)
    let log = try RecordingEventLog.decodeJSON(Data(contentsOf: RecordingFileNaming.eventsSidecarURL(for: masterURL)))
    let plan = RecordingRenderPlan.make(
        eventLog: log,
        sourceSize: info.naturalSize,
        duration: info.duration.seconds,
        frameRate: info.frameRate,
        config: config
    )
    let renderer = RecordingFrameRenderer()
    let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CIContext(options: [.workingColorSpace: sRGB, .outputColorSpace: sRGB, .cacheIntermediates: false])

    let sourceGen = AVAssetImageGenerator(asset: asset)
    sourceGen.requestedTimeToleranceBefore = .zero
    sourceGen.requestedTimeToleranceAfter = .zero
    let outputGen = AVAssetImageGenerator(asset: AVURLAsset(url: exportedURL))
    outputGen.requestedTimeToleranceBefore = .zero
    outputGen.requestedTimeToleranceAfter = .zero

    var diffs: [Double] = []
    for t in times {
        let cm = CMTime(seconds: t, preferredTimescale: 600)
        let source = try await sourceGen.image(at: cm)
        let exported = try await outputGen.image(at: cm).image
        let composed = renderer.renderFrame(
            sourceImage: CIImage(cgImage: source.image),
            at: source.actualTime.seconds,
            plan: plan
        )
        guard let reference = context.createCGImage(composed, from: CGRect(origin: .zero, size: plan.outputSize), format: .RGBA8, colorSpace: sRGB),
              let diff = meanAbsoluteDifference(reference, exported) else {
            check(false, "#106: could not build comparison frame at \(t)s")
            continue
        }
        diffs.append(diff)
    }
    return diffs
}

private func testExportSpeedBenchmarkIssue106() async throws {
    print("Running testExportSpeedBenchmarkIssue106 (generating 30s 2940x1912@60 synthetic recording)...")
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-106-bench-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let width = 2940
    let height = 1912
    let fps = 60
    let duration = 30.0
    let masterURL = tempDir.appending(path: "Quarterly report walkthrough.mp4")
    let genStart = ContinuousClock.now
    // P3-tagged like a recording from a wide-gamut display, so the timed path includes color tag propagation.
    try await generateSyntheticMP4(
        at: masterURL, width: width, height: height, fps: fps,
        frameCount: Int(duration) * fps, includeAudioTone: true, renderWorkspacePattern: true,
        colorProperties: colorTagsP3
    )
    print("  Generated master in \(genStart.duration(to: .now))")

    // Cursor path (points, scale 2) + clicks so auto-zoom, cursor redraw and ripples are all active.
    let pointW = Double(width) / 2.0
    let pointH = Double(height) / 2.0
    var samples: [RecordingEventLog.CursorSample] = []
    for t in stride(from: 0.0, through: duration, by: 1.0 / 60.0) {
        samples.append(.init(t: t, x: pointW * (0.5 + 0.35 * sin(t * 0.5)), y: pointH * (0.5 + 0.3 * cos(t * 0.4)), inside: true))
    }
    var events: [RecordingEventLog.InputEvent] = []
    for i in 0..<6 {
        let t = 2.0 + Double(i) * 4.5
        let x = pointW * (i % 2 == 0 ? 0.25 : 0.75)
        let y = pointH * (i % 3 == 0 ? 0.3 : 0.7)
        events.append(.mouseDown(t: t, x: x, y: y, button: .left, clickCount: 1, inside: true))
        events.append(.mouseUp(t: t + 0.1, x: x, y: y, button: .left, inside: true))
    }
    let log = makeTestLog(width: width, height: height, duration: duration, fps: fps, cursorSamples: samples, events: events)
    try RecordingEventLogWriter.write(log, to: RecordingFileNaming.eventsSidecarURL(for: masterURL))

    var framedConfig = RecordingExportConfig.default
    framedConfig.frameStyle = .framedDefault
    var p1080Config = RecordingExportConfig.default
    p1080Config.resolution = .p1080

    let cases: [(String, RecordingExportConfig)] = [
        ("source H.264", .default),
        ("source H.264 + frame", framedConfig),
        ("1080p H.264", p1080Config),
    ]
    var rows: [ExportSpeedRow] = []
    for (index, (label, config)) in cases.enumerated() {
        let out = tempDir.appending(path: "Export \(index).mp4")
        var row = try await benchmarkExportSpeed(label: label, masterURL: masterURL, outputURL: out, config: config, duration: duration)
        if row.exportSeconds > duration {
            // One retry: a busy machine can stall a single run (seen 26 s and 75 s one-offs under load).
            print(String(format: "  [%@] first run took %.2f s; retrying once", label, row.exportSeconds))
            try? fm.removeItem(at: out)
            row = try await benchmarkExportSpeed(label: label, masterURL: masterURL, outputURL: out, config: config, duration: duration)
        }
        rows.append(row)
        let diffs = try await compareExportedFrames(
            masterURL: masterURL, exportedURL: out, config: config,
            times: [0.5, 2.05, 6.6, 12.0, 21.5, 29.0]
        )
        let worst = diffs.max() ?? .infinity
        print("  [\(label)] frame mean-abs-diff vs reference render (0-255): \(diffs.map { String(format: "%.2f", $0) }.joined(separator: ", "))")
        // Mean abs diff includes H.264 loss and the image generator's 709→sRGB readback (~5/255 on this
        // synthetic clip for both the pre- and post-#106 pipelines); a real render regression is far larger.
        check(worst <= 6.5, "#106 [\(label)]: exported frames match reference render (worst mean abs diff \(worst))")
        if let keepDir = ProcessInfo.processInfo.environment["MACSNAP_BENCH_KEEP_DIR"] {
            let kept = URL(filePath: keepDir, directoryHint: .isDirectory).appending(path: "Export \(index).mp4")
            try? fm.removeItem(at: kept)
            try? fm.copyItem(at: out, to: kept)
        }
        try? fm.removeItem(at: out)
    }

    #if DEBUG
    let build = "Debug (-Onone)"
    #else
    let build = "Release (-O)"
    #endif
    print("  Export speed, 30 s \(width)x\(height)@\(fps) P3-tagged master, \(build):")
    print("  | case | output | decode | decode+render | full export | real-time factor | peak mem | mid-export growth | progress callbacks |")
    for r in rows {
        print(String(
            format: "  | %@ | %dx%d | %.2f s | %.2f s | %.2f s | %.2fx | %.0f MB | %+.0f MB | %d |",
            r.label, Int(r.outputSize.width), Int(r.outputSize.height),
            r.decodeSeconds, r.decodeRenderSeconds, r.exportSeconds, duration / r.exportSeconds,
            r.peakMemMB, r.memGrowthMB, r.progressSteps
        ))
    }
    for r in rows {
        check(r.exportSeconds <= duration, "#106 [\(r.label)]: 30 s export finishes in real time or faster (took \(r.exportSeconds) s)")
        check(r.memGrowthMB < 150, "#106 [\(r.label)]: memory does not grow during export (\(r.memGrowthMB) MB)")
        check(r.progressSteps >= 20, "#106 [\(r.label)]: progress advances in small steps (\(r.progressSteps) callbacks)")
    }
}

// MARK: - Issue #123: post-stop card exports with the recording's saved edits

/// Records the config and edits the post-stop card hands its export runner.
private nonisolated final class PostStopExportCapture: Sendable {
    typealias Value = (config: RecordingExportConfig, edits: RecordingPostStopEdits?)
    private let value = Mutex<Value?>(nil)

    func withLock<R>(_ body: (inout Value?) -> R) -> R {
        value.withLock { body(&$0) }
    }
}

/// Polls `condition` on the main actor until it holds or `timeout` passes.
private func waitUntil(timeout: Double, _ condition: () -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeout * 1000)))
    while !condition() {
        if ContinuousClock.now > deadline { return false }
        try await Task.sleep(for: .milliseconds(20))
    }
    return true
}

private func testPostStopExportUsesSavedEditsIssue123(screenshotDir: URL?) async throws {
    print("Running testPostStopExportUsesSavedEditsIssue123...")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "macsnap-123-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    // 4 s 640x360 recording with cursor movement and a click, like a short real capture.
    let masterURL = tempDir.appending(path: "Quarterly report.mp4")
    try await generateSyntheticMP4(at: masterURL, width: 640, height: 360, fps: 30, frameCount: 120, renderWorkspacePattern: true)
    let log = makeTestLog(
        width: 640,
        height: 360,
        duration: 4.0,
        fps: 30,
        cursorSamples: [
            .init(t: 0.0, x: 80, y: 60, inside: true),
            .init(t: 1.2, x: 220, y: 120, inside: true),
            .init(t: 3.0, x: 120, y: 140, inside: true),
        ],
        events: [
            .mouseDown(t: 1.2, x: 220, y: 120, button: .left, clickCount: 1, inside: true),
            .mouseUp(t: 1.3, x: 220, y: 120, button: .left, inside: true),
        ]
    )
    try RecordingEventLogWriter.write(log, to: RecordingFileNaming.eventsSidecarURL(for: masterURL))

    func capturingModel(for url: URL, into captured: PostStopExportCapture) -> RecordingPostStopModel {
        RecordingPostStopModel(
            masterVideoURL: url,
            eventLog: nil,
            defaultConfig: .default,
            exportRunner: { master, _, config, edits, _, _ in
                captured.withLock { $0 = (config, edits) }
                return RecordingExportResult(outputURL: master, outputSize: .zero, duration: 0, segmentCount: 0)
            },
            notify: { _, _ in },
            shouldShowCompletionNotification: { false },
            onDismiss: {}
        )
    }

    // 1. No edit file: the card exports exactly as before (Settings defaults, planner zoom, no trim).
    do {
        let captured = PostStopExportCapture()
        let model = capturingModel(for: masterURL, into: captured)
        check(!model.hasSavedEdits, "#123: no edit file -> card reports no saved edits")
        check(model.exportSummaryText == "MP4 · H.264 · Source", "#123: no edit file -> summary unchanged (got '\(model.exportSummaryText)')")
        check(model.exportOptionsFootnote == "Defaults come from Settings → Recording.", "#123: no edit file -> footnote unchanged")
        model.prepareMetadata()
        await model.waitForPreparation()
        let planned = ZoomPlanner.plan(log: log, config: RecordingExportConfig.default.plannerConfig).count
        check(model.detectedSegmentCount == planned, "#123: no edit file -> zoom count from planner (\(planned))")
        model.startExport()
        _ = try await waitUntil(timeout: 10) { !model.phase.isExporting }
        check(captured.withLock { $0?.config } == .default, "#123: no edit file -> export config is the Settings default")
        check(captured.withLock { $0 != nil && $0?.edits == nil }, "#123: no edit file -> no segment or trim overrides")
    }

    // Saved edits: custom gradient frame, trim, and two hand-placed zooms.
    let customFrame = RecordingFrameStyle(
        isEnabled: true,
        background: .gradient(
            topLeading: .init(red: 0.90, green: 0.40, blue: 0.20),
            bottomTrailing: .init(red: 0.95, green: 0.55, blue: 0.25)
        ),
        paddingFraction: 0.10,
        cornerRadius: 30.0,
        shadowRadius: 20.0,
        shadowOpacity: 0.5
    )
    let zoomA = ZoomSegment(startTime: 1.0, endTime: 2.2, zoomLevel: 1.8, focus: .center, source: .manual, isUserEdited: true)
    let zoomB = ZoomSegment(startTime: 2.6, endTime: 3.4, zoomLevel: 1.5, focus: ZoomFocusPoint(x: 0.3, y: 0.4), source: .manual, isUserEdited: true)
    let project = RecordingEditProject(
        autoZoomEnabled: true,
        segments: [zoomA, zoomB],
        trimRange: RecordingTrimRange(startTime: 0.5, endTime: 3.5),
        frameStyle: customFrame,
        exportCodec: .h264,
        exportResolution: .source
    )
    let projectURL = RecordingFileNaming.editProjectSidecarURL(for: masterURL)
    try project.saveAtomically(to: projectURL)
    let projectBytes = try Data(contentsOf: projectURL)

    // 2. Summary row and options reflect the edits; card overrides apply to one export and never rewrite the file.
    do {
        let captured = PostStopExportCapture()
        let model = capturingModel(for: masterURL, into: captured)
        check(model.hasSavedEdits, "#123: edit file -> card reports saved edits")
        check(model.frameStyleEnabled, "#123: edit file with custom frame -> frame toggle starts on")
        check(model.exportSummaryText == "MP4 · H.264 · Source · Framed", "#123: summary shows Framed (got '\(model.exportSummaryText)')")
        check(model.exportOptionsFootnote.hasPrefix("Starts from this recording’s edits."), "#123: footnote says the card starts from the edits")
        model.prepareMetadata()
        await model.waitForPreparation()
        check(model.zoomSummaryText == "2 zooms", "#123: zoom count is the edited segment count (got '\(model.zoomSummaryText)')")
        check(model.formattedDuration == "0:03", "#123: duration shows the trimmed length (got '\(model.formattedDuration)')")

        model.startExport()
        _ = try await waitUntil(timeout: 10) { !model.phase.isExporting }
        let saved = captured.withLock { $0 }
        check(saved?.config.frameStyle == customFrame, "#123: export uses the project's custom frame")
        check(saved?.edits?.segments == [zoomA, zoomB], "#123: export uses the edited zoom segments")
        check(saved?.edits?.trimRange == project.trimRange, "#123: export uses the saved trim")

        model.codec = RecordingExportCodec.hevc
        model.resolution = RecordingExportResolution.p1080
        model.frameStyleEnabled = false
        model.startExport()
        _ = try await waitUntil(timeout: 10) { !model.phase.isExporting }
        let overridden = captured.withLock { $0 }
        check(overridden?.config.codec == .hevc && overridden?.config.resolution == .p1080, "#123: card codec/resolution apply to this export")
        check(overridden?.config.frameStyle == RecordingFrameStyle.none, "#123: frame toggle off -> no frame")

        model.frameStyleEnabled = true
        model.startExport()
        _ = try await waitUntil(timeout: 10) { !model.phase.isExporting }
        check(captured.withLock { $0?.config.frameStyle } == customFrame, "#123: frame toggle back on -> project's frame, not framedDefault")

        model.zoomStyle = model.zoomStyle == ZoomStyle.clicks ? ZoomStyle.follow : ZoomStyle.clicks
        model.startExport()
        _ = try await waitUntil(timeout: 10) { !model.phase.isExporting }
        check(captured.withLock { $0 != nil && $0?.edits?.segments == nil }, "#123: different zoom style in card -> zoom replanned for this export")
        check(model.exportOptionsFootnote.hasPrefix("Zoom is replanned"), "#123: footnote warns edited zooms aren't used after a zoom style change (got '\(model.exportOptionsFootnote)')")
        check(captured.withLock { $0?.edits?.trimRange } == project.trimRange, "#123: trim still applies after zoom style change")

        check((try? Data(contentsOf: projectURL)) == projectBytes, "#123: card option changes never rewrite the edit file")
    }

    // 2b. A custom frame switched off in the editor is still the one used when the card turns the frame on.
    do {
        var offFrame = customFrame
        offFrame.isEnabled = false
        var offProject = project
        offProject.frameStyle = offFrame
        try offProject.saveAtomically(to: projectURL)
        let captured = PostStopExportCapture()
        let model = capturingModel(for: masterURL, into: captured)
        check(!model.frameStyleEnabled, "#123: custom frame switched off in editor -> card toggle starts off")
        model.frameStyleEnabled = true
        model.startExport()
        _ = try await waitUntil(timeout: 10) { !model.phase.isExporting }
        check(captured.withLock { $0?.config.frameStyle } == customFrame, "#123: card turns frame on -> project's own (disabled) frame style, not framedDefault")
        try project.saveAtomically(to: projectURL)
    }

    // 3. Frames: the card export matches the editor export of the same project.
    do {
        let editor = RecordingEditorModel(masterVideoURL: masterURL, defaultConfig: .default, persistsToDisk: false)
        await editor.load()
        check(editor.isLoaded, "#123: editor loaded the edited recording")
        editor.startExport()
        let editorDone = try await waitUntil(timeout: 120) { !editor.exportPhase.isExporting }
        guard editorDone, case let .completed(editorResult, _) = editor.exportPhase else {
            check(false, "#123: editor export did not complete (\(editor.exportPhase))")
            return
        }
        editor.tearDown()

        let card = RecordingPostStopModel(
            masterVideoURL: masterURL,
            eventLog: nil,
            defaultConfig: .default,
            notify: { _, _ in },
            shouldShowCompletionNotification: { false },
            onDismiss: {}
        )
        card.startExport()
        let cardDone = try await waitUntil(timeout: 120) { !card.phase.isExporting }
        guard cardDone, case let .completed(cardResult) = card.phase else {
            check(false, "#123: card export did not complete (\(card.phase))")
            return
        }
        check(cardResult.outputURL != editorResult.outputURL, "#123: card and editor wrote separate files")
        check(cardResult.outputSize == editorResult.outputSize, "#123: card output size \(cardResult.outputSize) matches editor \(editorResult.outputSize)")
        let cardDuration = try await AVURLAsset(url: cardResult.outputURL).load(.duration).seconds
        let editorDuration = try await AVURLAsset(url: editorResult.outputURL).load(.duration).seconds
        checkApprox(cardDuration, 3.0, tolerance: 0.1, "#123: card export is trimmed to 3 s (got \(cardDuration))")
        checkApprox(cardDuration, editorDuration, tolerance: 0.05, "#123: card and editor durations match")

        let cardGen = AVAssetImageGenerator(asset: AVURLAsset(url: cardResult.outputURL))
        let editorGen = AVAssetImageGenerator(asset: AVURLAsset(url: editorResult.outputURL))
        for gen in [cardGen, editorGen] {
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
        }
        var worst = 0.0
        for t in [0.2, 0.9, 1.3, 2.3, 2.8] {
            let time = CMTime(seconds: t, preferredTimescale: 600)
            let cardFrame = try await cardGen.image(at: time).image
            let editorFrame = try await editorGen.image(at: time).image
            guard let diff = meanAbsoluteDifference(cardFrame, editorFrame) else {
                check(false, "#123: could not compare frames at \(t)s")
                continue
            }
            worst = max(worst, diff)
            if t == 0.2 {
                // Top-left corner sits in the frame padding: it must be the custom orange, not slate or video.
                let corner = cardFrame.cropping(to: CGRect(x: 2, y: 2, width: 1, height: 1))
                let rgb = corner.flatMap { image -> [UInt8]? in
                    var px = [UInt8](repeating: 0, count: 4)
                    let ok = px.withUnsafeMutableBytes { raw -> Bool in
                        guard let ctx = CGContext(
                            data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                        ) else { return false }
                        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                        return true
                    }
                    return ok ? px : nil
                }
                check(rgb.map { Int($0[0]) > 180 && Int($0[2]) < 110 } ?? false,
                      "#123: card export padding shows the custom orange frame (got \(rgb ?? []))")
            }
        }
        check(worst <= 0.5, "#123: card frames match editor frames (worst mean diff \(String(format: "%.3f", worst))/255 ≤ 0.5)")
        print("  #123 card vs editor worst mean frame diff: \(String(format: "%.3f", worst))/255")
        check((try? Data(contentsOf: projectURL)) == projectBytes, "#123: exporting from the card leaves the edit file untouched")
    }

    // 4. Corrupt edit file: falls back to today's behavior, no crash, file left as it was.
    do {
        let corruptMaster = tempDir.appending(path: "Team sync.mp4")
        let corruptURL = RecordingFileNaming.editProjectSidecarURL(for: corruptMaster)
        let corruptBytes = Data(#"{"schemaVersion": 1, "segments": "#.utf8)
        try corruptBytes.write(to: corruptURL)
        let captured = PostStopExportCapture()
        let model = capturingModel(for: corruptMaster, into: captured)
        check(!model.hasSavedEdits, "#123: corrupt edit file -> treated as no saved edits")
        check(model.exportSummaryText == "MP4 · H.264 · Source", "#123: corrupt edit file -> default summary")
        model.startExport()
        _ = try await waitUntil(timeout: 10) { !model.phase.isExporting }
        check(captured.withLock { $0?.config } == .default, "#123: corrupt edit file -> default export config")
        check(captured.withLock { $0 != nil && $0?.edits == nil }, "#123: corrupt edit file -> no overrides")
        check((try? Data(contentsOf: corruptURL)) == corruptBytes, "#123: corrupt edit file left untouched")
    }

    // 5. Screenshots: card and export options for a recording with saved edits.
    if let dir = screenshotDir {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let sampleURL = tempDir.appending(path: "MacSnap Recording 2026-12-06 at 19.25.22.mp4")
        var sampleProject = project
        sampleProject.trimRange = RecordingTrimRange(startTime: 2.0, endTime: 26.0)
        try sampleProject.saveAtomically(to: RecordingFileNaming.editProjectSidecarURL(for: sampleURL))
        let appearances: [(suffix: String, appearance: NSAppearance.Name, backdrop: Color)] = [
            ("light", .aqua, Color(nsColor: NSColor(calibratedWhite: 0.90, alpha: 1.0))),
            ("dark", .darkAqua, Color(nsColor: NSColor(calibratedWhite: 0.12, alpha: 1.0))),
        ]
        for entry in appearances {
            let model = RecordingPostStopModel(
                masterVideoURL: sampleURL,
                eventLog: nil,
                defaultConfig: .default,
                notify: { _, _ in },
                shouldShowCompletionNotification: { false },
                onDismiss: {}
            )
            model.configureForPreview(phase: .ready, durationSeconds: 29, detectedSegmentCount: 2, thumbnail: makePostStopPreviewThumbnail())
            let cardView = RecordingPostStopView(model: model, tracksPointer: false, isHovering: true, loadsMediaOnAppear: false)
                .environment(\.recordingSurfaceUsesMaterial, true)
            let cardHeight = Double(NSHostingView(rootView: cardView).fittingSize.height).rounded(.up)
            try renderOffscreenView(
                ZStack { entry.backdrop; cardView },
                size: CGSize(width: RecordingPostStopView.cardWidth + 32, height: cardHeight + 32),
                appearance: entry.appearance,
                to: dir.appending(path: "card-with-edits-\(entry.suffix).png")
            )
            let options = RecordingPostStopExportOptions(model: model)
            let optionsSize = NSHostingView(rootView: options).fittingSize
            try renderOffscreenView(
                ZStack { entry.backdrop; options },
                size: CGSize(width: Double(optionsSize.width).rounded(.up) + 32, height: Double(optionsSize.height).rounded(.up) + 32),
                appearance: entry.appearance,
                to: dir.appending(path: "export-options-with-edits-\(entry.suffix).png")
            )
        }
        print("  Saved #123 screenshots to \(dir.path(percentEncoded: false))")
    }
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
        var editorScreenshotDir: URL?
        var polishScreenshotDir: URL?
        var recordingStartScreenshotDir: URL?
        var cleanRecordingsScreenshotDir: URL?
        var shortcutOverlayScreenshotDir: URL?
        var toolbarMenuStateScreenshotDir: URL?
        var exportSheetScreenshotDir: URL?
        var postStopScreenshotDir: URL?
        var libraryEditorScreenshotDir: URL?
        var editorLayoutScreenshotDir: URL?
        var recordingChromeScreenshotDir: URL?
        if let flagIndex = args.firstIndex(of: "--save-recording-chrome-screenshots"), flagIndex + 1 < args.count {
            recordingChromeScreenshotDir = URL(filePath: args[flagIndex + 1], directoryHint: .isDirectory)
        }
        var inspectorBackScreenshotDir: URL?
        if let flagIndex = args.firstIndex(of: "--save-inspector-back-screenshots"), flagIndex + 1 < args.count {
            inspectorBackScreenshotDir = URL(filePath: args[flagIndex + 1], directoryHint: .isDirectory)
        }
        var timelineZoomScreenshotDir: URL?
        if let flagIndex = args.firstIndex(of: "--save-timeline-zoom-screenshots"), flagIndex + 1 < args.count {
            timelineZoomScreenshotDir = URL(filePath: args[flagIndex + 1], directoryHint: .isDirectory)
        }
        if let flagIndex = args.firstIndex(of: "--save-polish-screenshots"), flagIndex + 1 < args.count {
            polishScreenshotDir = URL(filePath: args[flagIndex + 1], directoryHint: .isDirectory)
        }
        if let flagIndex = args.firstIndex(of: "--save-editor-screenshots"), flagIndex + 1 < args.count {
            editorScreenshotDir = URL(filePath: args[flagIndex + 1], directoryHint: .isDirectory)
        }
        if let flagIndex = args.firstIndex(of: "--save-recording-start-screenshots"), flagIndex + 1 < args.count {
            recordingStartScreenshotDir = URL(filePath: args[flagIndex + 1], directoryHint: .isDirectory)
        }
        if let flagIndex = args.firstIndex(of: "--save-clean-recordings-screenshots"), flagIndex + 1 < args.count {
            cleanRecordingsScreenshotDir = URL(filePath: args[flagIndex + 1], directoryHint: .isDirectory)
        }
        if let flagIndex = args.firstIndex(of: "--save-shortcut-overlay-screenshots"), flagIndex + 1 < args.count {
            shortcutOverlayScreenshotDir = URL(filePath: args[flagIndex + 1], directoryHint: .isDirectory)
        }
        if let flagIndex = args.firstIndex(of: "--save-toolbar-menu-state-screenshots"), flagIndex + 1 < args.count {
            toolbarMenuStateScreenshotDir = URL(filePath: args[flagIndex + 1], directoryHint: .isDirectory)
        }
        if let flagIndex = args.firstIndex(of: "--save-export-sheet-screenshots"), flagIndex + 1 < args.count {
            exportSheetScreenshotDir = URL(filePath: args[flagIndex + 1], directoryHint: .isDirectory)
        }
        if let flagIndex = args.firstIndex(of: "--save-post-stop-screenshots"), flagIndex + 1 < args.count {
            postStopScreenshotDir = URL(filePath: args[flagIndex + 1], directoryHint: .isDirectory)
        }
        if let flagIndex = args.firstIndex(of: "--save-library-editor-screenshots"), flagIndex + 1 < args.count {
            libraryEditorScreenshotDir = URL(filePath: args[flagIndex + 1], directoryHint: .isDirectory)
        }
        if let flagIndex = args.firstIndex(of: "--save-editor-layout-screenshots"), flagIndex + 1 < args.count {
            editorLayoutScreenshotDir = URL(filePath: args[flagIndex + 1], directoryHint: .isDirectory)
        }
        var postStopEditsScreenshotDir: URL?
        if let flagIndex = args.firstIndex(of: "--save-post-stop-edits-screenshots"), flagIndex + 1 < args.count {
            postStopEditsScreenshotDir = URL(filePath: args[flagIndex + 1], directoryHint: .isDirectory)
        }

        do {
            #if MACSNAP_RENDER_METRICS
            if args.contains("--measure-editor-perf") {
                try await runEditorPerformanceMeasurementIssue83()
                print("Results: \(passedCount) passed, \(failedCount) failed")
                exit(failedCount > 0 ? 1 : 0)
            }
            #endif
            if args.contains("--export-master-color-only") {
                try await testExportColorsMatchMasterIssue116()
                print("Results: \(passedCount) passed, \(failedCount) failed")
                exit(failedCount > 0 ? 1 : 0)
            }
            if args.contains("--export-color-only") {
                try await testExportColorsMatchLegacyPathIssue106()
                try await testExportColorsMatchMasterIssue116()
                print("Results: \(passedCount) passed, \(failedCount) failed")
                exit(failedCount > 0 ? 1 : 0)
            }
            if args.contains("--export-speed-only") {
                try await testExportSpeedBenchmarkIssue106()
                print("Results: \(passedCount) passed, \(failedCount) failed")
                exit(failedCount > 0 ? 1 : 0)
            }
            if args.contains("--redact-only") {
                testSensitiveTextRulesIssue96()
                try await testSensitiveRegionDetectorIssue96()
                print("Results: \(passedCount) passed, \(failedCount) failed")
                exit(failedCount > 0 ? 1 : 0)
            }
            if args.contains("--scroll-only") {
                testScrollStitcherIssue95()
                print("Results: \(passedCount) passed, \(failedCount) failed")
                exit(failedCount > 0 ? 1 : 0)
            }
            if args.contains("--timeline-zoom-only") {
                try await testTimelineZoomAndTrimHandlesIssue105(screenshotDir: timelineZoomScreenshotDir)
                print("Results: \(passedCount) passed, \(failedCount) failed")
                exit(failedCount > 0 ? 1 : 0)
            }
            if args.contains("--inspector-back-only") {
                try testInspectorBackIssue117(screenshotDir: inspectorBackScreenshotDir)
                print("Results: \(passedCount) passed, \(failedCount) failed")
                exit(failedCount > 0 ? 1 : 0)
            }
            if args.contains("--post-stop-edits-only") {
                try await testPostStopExportUsesSavedEditsIssue123(screenshotDir: postStopEditsScreenshotDir)
                print("Results: \(passedCount) passed, \(failedCount) failed")
                exit(failedCount > 0 ? 1 : 0)
            }
            if args.contains("--pacing-only") {
                try testPacingEngineIssue94()
                print("Results: \(passedCount) passed, \(failedCount) failed")
                exit(failedCount > 0 ? 1 : 0)
            }
            try testEventLogSchemaAndPrivacy()
            try testEventLogSchemaVersionValidation()
            testCoordinateMapping()
            testTimestampAlignmentAndWriter()
            testPauseTimeShiftingIssue47()
            testFileNaming()
            try testZoomPlanner()
            try testPacingEngineIssue94()
            testCameraSpringAndDeadZone()
            try testSmartZoom2EvaluationAndInvariants()
            try testFollowCursorAndClicksOnlyIssue41()
            try testShotCameraIssue43()
            try testRecordingGapsIssue45()
            testPlannerLogicIssue127()
            if args.contains("--planner-only") {
                print("Results: \(passedCount) passed, \(failedCount) failed")
                exit(failedCount > 0 ? 1 : 0)
            }
            testCursorTimeline()
            await testSessionBridgeA3AndA4()
            try await testCoordinatorA1A2A4StateMachine()
            try await testCoordinatorPauseRestartDiscardIssue47()
            try await testJoinPausedSegmentsIssue47()
            try await testPausedSegmentTimelineIssue47Review()
            try await testPausedSegmentSecondReviewIssue47()
            try await testRecordingStartIssue48(screenshotDir: recordingStartScreenshotDir)
            try testToolbarMenuStateIssue80(screenshotDir: toolbarMenuStateScreenshotDir)
            try testRecordingChromeIssue104(screenshotDir: recordingChromeScreenshotDir)
            try await testWarmUpIssue104Review()
            try await testCleanRecordingsIssue49(screenshotDir: cleanRecordingsScreenshotDir)
            try await testIssue49ReviewExtras()
            try await testShortcutOverlayIssue51(screenshotDir: shortcutOverlayScreenshotDir)
            try await testPostStopPanelDetachesRunningExport()
            try await testPostStopStaleExportTaskCannotResetState()
            try await testPostStopCardIssue79(screenshotDir: postStopScreenshotDir)
            try await testPostStopExportUsesSavedEditsIssue123(screenshotDir: postStopEditsScreenshotDir)
            try await testExporterMoveFailureCleanupAndRetry()
            try await testExporterEventLogErrorsAndWarnings()
            try await testEndToEndAutoZoomExport(screenshotDir: screenshotDir)
            try await testSyntheticVideoAndLibraryIntegration()
            testEditorTrimAndSegmentOperations()
            try testEditProjectFileAndVersionMigration()
            try testZoomCameraFeelIssue128()
            try testEditorModelUndoRedoAndPersistence()
            try testEditorC1SliderUndoSessionsAndDiscreteEdits()
            try await testEditorC2UndoClearingOnSwitchAndC6ExternalUndoObservation()
            try await testEditorC3UnreadableProjectProtectionAndB4Banner()
            try await testEditorC4LibraryRenameTrashAndMinorPersistence()
            try await testGIFC5DurationCapDelayAccumulationAndB3B4()
            try testWaveformNonContiguousBlockBuffer()
            try await testEndToEndEditorExportMP4AndGIF(editorScreenshotDir: editorScreenshotDir)
            try testEditorPolishIssue50(screenshotDir: polishScreenshotDir)
            try testExportSheetIssue81(screenshotDir: exportSheetScreenshotDir)
            try testZoomSegmentEditingIssue77()
            try testEditorLayoutAndPolishIssue78(screenshotDir: editorLayoutScreenshotDir)
            try await testEditorPerformanceAndWaveformIssue83()
            try await testTimelineZoomAndTrimHandlesIssue105(screenshotDir: timelineZoomScreenshotDir)
            try testInspectorBackIssue117(screenshotDir: inspectorBackScreenshotDir)
            try await testVFRStaticScreen60FPSExportAndPreview()
            try await testRetinaSourceResolution60FPSAndTrimmedAudioExport()
            try await testRecordingPolishPermissionsHotkeyTempCleanupAndAccessibility()
            testWindowActivationPolicyAndMatching()
            try await testLibraryEditorIssue82(screenshotDir: libraryEditorScreenshotDir)
            // Issue #97: export presets engine.
            testReframeGeometryIssue97()
            testReframeFocusSweepIssue97()
            testReframeTimelineIssue97()
            try testExportPresetResolverIssue97()
            try await testExportPresetOfflineExportsIssue97()
            try await testExportColorsMatchLegacyPathIssue106()
            try await testExportColorsMatchMasterIssue116()
            testSensitiveTextRulesIssue96()
            try await testSensitiveRegionDetectorIssue96()
            testScrollStitcherIssue95()
            try await testLibraryReloadCoalescerIssue119()
            try await testLibraryFolderWatcherIssue119()
            if runBenchmark {
                try await testBenchmark60s1080p60AndCancel()
                try await testExportSpeedBenchmarkIssue106()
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
