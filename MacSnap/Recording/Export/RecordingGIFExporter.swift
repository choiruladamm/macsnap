import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

/// Off-main-actor, cancellable ImageIO animated GIF exporter for short edited recording clips.
///
/// Reuses `RecordingRenderPlan` and `RecordingVideoCompositor` via `AVAssetReaderVideoCompositionOutput`
/// so exported GIFs match the live editor preview and MP4 export (zoom segments, cursor redraw,
/// frame styling, and trim range) while never mutating the raw master recording or `.events.json`.
nonisolated enum RecordingGIFExporter {
    @concurrent
    static func export(
        masterVideoURL: URL,
        eventLogURL: URL? = nil,
        overrideSegments: [ZoomSegment]? = nil,
        trimRange: RecordingTrimRange? = nil,
        outputURL: URL? = nil,
        renderConfig: RecordingExportConfig = .default,
        gifConfig: RecordingGIFExportConfig = .default,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> RecordingExportResult {
        try Task.checkCancellation()

        let fm = FileManager.default
        guard fm.fileExists(atPath: masterVideoURL.path(percentEncoded: false)) else {
            throw RecordingExportError.masterFileMissing(masterVideoURL)
        }

        let resolvedEventLogURL = eventLogURL ?? RecordingFileNaming.eventsSidecarURL(for: masterVideoURL)
        let eventLog: RecordingEventLog?
        if fm.fileExists(atPath: resolvedEventLogURL.path(percentEncoded: false)),
           let data = try? Data(contentsOf: resolvedEventLogURL) {
            eventLog = try? RecordingEventLog.decodeJSON(data)
        } else {
            eventLog = nil
        }

        let asset = AVURLAsset(url: masterVideoURL)
        let videoInfo = try await RecordingVideoCompositionBuilder.loadVideoInfo(for: asset)
        try Task.checkCancellation()

        let totalDuration = videoInfo.duration.seconds
        let activeTrim = (trimRange ?? .full(duration: totalDuration)).clamped(to: totalDuration)
        let clipDuration = activeTrim.duration
        guard clipDuration > 0 else {
            throw RecordingExportError.exportFailed("Trimmed duration is empty.")
        }

        let fps = gifConfig.clampedFrameRate
        let outputSize = gifConfig.resolvedOutputSize(for: videoInfo.naturalSize)
        let frameDelay = 1.0 / Double(fps)
        let maxFrames = RecordingGIFExportConfig.maxFrameCount

        let renderPlan = RecordingRenderPlan.make(
            eventLog: eventLog,
            overrideSegments: overrideSegments,
            overrideOutputSize: outputSize,
            sourceSize: videoInfo.naturalSize,
            duration: totalDuration,
            frameRate: Double(fps),
            config: renderConfig
        )

        let videoComposition = RecordingVideoCompositionBuilder.makeVideoComposition(
            videoTrackID: videoInfo.track.trackID,
            duration: videoInfo.duration,
            renderPlan: renderPlan
        )

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw RecordingExportError.exportFailed(error.localizedDescription)
        }

        let readStart = CMTime(seconds: activeTrim.startTime, preferredTimescale: 600)
        let readDuration = CMTime(seconds: clipDuration, preferredTimescale: 600)
        reader.timeRange = CMTimeRange(start: readStart, duration: readDuration)

        let readerOutput = AVAssetReaderVideoCompositionOutput(
            videoTracks: [videoInfo.track],
            videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            ]
        )
        readerOutput.videoComposition = videoComposition
        readerOutput.alwaysCopiesSampleData = false

        guard reader.canAdd(readerOutput) else {
            throw RecordingExportError.exportFailed("Could not configure GIF video reader output.")
        }
        reader.add(readerOutput)

        let destinationURL = outputURL ?? RecordingFileNaming.gifExportURL(for: masterVideoURL)
        let tempURL = destinationURL
            .deletingLastPathComponent()
            .appending(path: ".macsnap-gif-\(UUID().uuidString).gif")
        try? fm.removeItem(at: tempURL)

        guard let gifDestination = CGImageDestinationCreateWithURL(
            tempURL as CFURL,
            UTType.gif.identifier as CFString,
            0,
            nil
        ) else {
            throw RecordingExportError.exportFailed("Could not create GIF file destination.")
        }

        let fileProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: gifConfig.clampedLoopCount,
            ],
        ]
        CGImageDestinationSetProperties(gifDestination, fileProperties as CFDictionary)

        let frameProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: frameDelay,
                kCGImagePropertyGIFUnclampedDelayTime: frameDelay,
            ],
        ]

        guard reader.startReading() else {
            try? fm.removeItem(at: tempURL)
            throw RecordingExportError.exportFailed(
                reader.error?.localizedDescription ?? "Could not start reading recording frames."
            )
        }

        onProgress?(0.0)

        var writtenFrames = 0
        var nextAllowedPTS = activeTrim.startTime - 0.0005
        let fallbackCIContext = CIContext(options: [.cacheIntermediates: false])

        while writtenFrames < maxFrames {
            if Task.isCancelled {
                reader.cancelReading()
                try? fm.removeItem(at: tempURL)
                throw RecordingExportError.cancelled
            }

            let stepResult: FrameStepResult = autoreleasepool {
                guard let sampleBuffer = readerOutput.copyNextSampleBuffer() else {
                    return .finished
                }

                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                let ptsSeconds = (pts.isValid && pts.seconds.isFinite) ? pts.seconds : activeTrim.startTime
                if ptsSeconds < nextAllowedPTS {
                    return .skipped
                }

                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                    return .skipped
                }

                guard let cgImage = makeCGImage(from: pixelBuffer, fallbackContext: fallbackCIContext) else {
                    return .skipped
                }

                CGImageDestinationAddImage(gifDestination, cgImage, frameProperties as CFDictionary)
                return .written(ptsSeconds: ptsSeconds)
            }

            switch stepResult {
            case .finished:
                nextAllowedPTS = .infinity
            case .skipped:
                continue
            case let .written(ptsSeconds):
                writtenFrames += 1
                nextAllowedPTS = ptsSeconds + frameDelay - 0.002
                let relative = max(0.0, ptsSeconds - activeTrim.startTime)
                let fraction = min(max(relative / max(0.01, clipDuration), 0.0), 0.95)
                onProgress?(fraction)
            }

            if nextAllowedPTS == .infinity {
                break
            }
        }

        if Task.isCancelled {
            reader.cancelReading()
            try? fm.removeItem(at: tempURL)
            throw RecordingExportError.cancelled
        }

        if reader.status == .failed {
            try? fm.removeItem(at: tempURL)
            throw RecordingExportError.exportFailed(
                reader.error?.localizedDescription ?? "Video decoding failed during GIF export."
            )
        }

        guard writtenFrames > 0 else {
            try? fm.removeItem(at: tempURL)
            throw RecordingExportError.exportFailed("No frames were rendered for GIF export.")
        }

        onProgress?(0.97)
        guard CGImageDestinationFinalize(gifDestination) else {
            try? fm.removeItem(at: tempURL)
            throw RecordingExportError.exportFailed("Failed to finalize GIF output file.")
        }

        if Task.isCancelled {
            try? fm.removeItem(at: tempURL)
            throw RecordingExportError.cancelled
        }

        let finalURL = outputURL ?? RecordingFileNaming.gifExportURL(for: masterVideoURL)
        if outputURL != nil {
            try? fm.removeItem(at: finalURL)
        }
        try fm.moveItem(at: tempURL, to: finalURL)

        onProgress?(1.0)

        return RecordingExportResult(
            outputURL: finalURL,
            outputSize: outputSize,
            duration: clipDuration,
            segmentCount: renderPlan.segments.count,
            frameCount: writtenFrames
        )
    }

    private enum FrameStepResult {
        case finished
        case skipped
        case written(ptsSeconds: Double)
    }

    private static func makeCGImage(
        from pixelBuffer: CVPixelBuffer,
        fallbackContext: CIContext
    ) -> CGImage? {
        var cgImage: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImage)
        if status == noErr, let cgImage {
            return cgImage
        }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        return fallbackContext.createCGImage(ciImage, from: ciImage.extent)
    }
}
