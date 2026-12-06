import CoreGraphics
import Foundation

/// Metadata-only output file size estimator for MP4 and Animated GIF exports.
///
/// Computes estimates purely from dimensions, frame rate, codec, and duration so nothing
/// runs off-metadata or while idle. Factors are calibrated against real macOS VideoToolbox
/// screen-recording MP4 output and ImageIO local-palette GIF output.
nonisolated enum RecordingExportSizeEstimator {
    /// Typical AAC audio bitrate matching `RecordingExporter`'s stereo audio encoding settings.
    static let estimatedAudioBitRate = 192_000.0
    /// Empirical ratio of actual VideoToolbox VBR output bitrate to the configured target ceiling
    /// for typical macOS screen recordings (calibrated on 2640×1160 @ 60 fps H.264).
    static let screenContentBitRateEfficiency = 0.36
    /// Empirical LZW-compressed bytes per pixel-frame for ImageIO animated GIFs with per-frame
    /// local color tables (calibrated on 800×352 @ 12 fps screen recordings).
    static let gifBytesPerPixelFrame = 0.115

    /// Target `AVVideoAverageBitRateKey` used by `RecordingExporter` for a given codec, size, and frame rate.
    static func targetVideoBitRate(
        codec: RecordingExportCodec,
        size: CGSize,
        frameRate: Double
    ) -> Int {
        let width = size.width.isFinite ? max(2, Int(size.width.rounded()) & ~1) : 2
        let height = size.height.isFinite ? max(2, Int(size.height.rounded()) & ~1) : 2
        let fps = frameRate.isFinite ? max(1, min(120, Int(frameRate.rounded()))) : 60

        let bitsPerPixelPerFrame: Double
        let minBitRate: Double
        let maxBitRate: Double

        switch codec {
        case .h264:
            bitsPerPixelPerFrame = 0.12
            minBitRate = 2_000_000
            maxBitRate = 120_000_000
        case .hevc:
            bitsPerPixelPerFrame = 0.08
            minBitRate = 1_500_000
            maxBitRate = 80_000_000
        }

        let rawBitRate = Double(width) * Double(height) * Double(fps) * bitsPerPixelPerFrame
        return Int(min(max(rawBitRate, minBitRate), maxBitRate).rounded())
    }

    /// Estimates exported MP4 file size in bytes from export settings and clip metadata.
    static func estimatedMP4Bytes(
        codec: RecordingExportCodec,
        outputSize: CGSize,
        frameRate: Double,
        duration: Double,
        hasAudioTrack: Bool
    ) -> Int64 {
        guard duration.isFinite,
              duration > 0,
              outputSize.width.isFinite,
              outputSize.height.isFinite,
              outputSize.width > 0,
              outputSize.height > 0 else {
            return 0
        }

        let targetVideoBitRate = Double(targetVideoBitRate(codec: codec, size: outputSize, frameRate: frameRate))
        let effectiveVideoBitRate = targetVideoBitRate * screenContentBitRateEfficiency
        let audioBitRate = hasAudioTrack ? estimatedAudioBitRate : 0.0
        let totalBytes = ((effectiveVideoBitRate + audioBitRate) / 8.0) * duration
        return max(0, Int64(totalBytes.rounded()))
    }

    /// Estimates exported Animated GIF file size in bytes from GIF settings and clip metadata.
    static func estimatedGIFBytes(
        config: RecordingGIFExportConfig,
        sourceSize: CGSize,
        duration: Double
    ) -> Int64 {
        guard duration.isFinite,
              duration > 0,
              sourceSize.width.isFinite,
              sourceSize.height.isFinite,
              sourceSize.width > 0,
              sourceSize.height > 0 else {
            return 0
        }

        let outputSize = config.resolvedOutputSize(for: sourceSize)
        let frameCount = config.estimatedFrameCount(forDuration: duration)
        guard frameCount > 0 else { return 0 }

        let pixelsPerFrame = Double(outputSize.width) * Double(outputSize.height)
        let totalBytes = pixelsPerFrame * Double(frameCount) * gifBytesPerPixelFrame
        return max(0, Int64(totalBytes.rounded()))
    }
}
