import CoreGraphics
import Foundation

/// Configuration for ImageIO animated GIF export of short trimmed recording clips.
nonisolated struct RecordingGIFExportConfig: Codable, Equatable, Sendable {
    static let minWidth = 240
    static let maxAllowedWidth = 1280
    static let minFrameRate = 5
    static let maxAllowedFrameRate = 30
    static let recommendedMaxDurationSeconds = 15.0
    static let maxDurationSeconds = 60.0
    static let maxFrameCount = 900

    static let widthPresets: [Int] = [480, 640, 800, 1080]
    static let frameRatePresets: [Int] = [10, 12, 15, 20]

    var maxWidth: Int
    var frameRate: Int
    /// GIF loop count (`0` means loop forever).
    var loopCount: Int

    static let `default` = RecordingGIFExportConfig(
        maxWidth: 800,
        frameRate: 12,
        loopCount: 0
    )

    var clampedMaxWidth: Int {
        min(max(maxWidth, Self.minWidth), Self.maxAllowedWidth)
    }

    var clampedFrameRate: Int {
        min(max(frameRate, Self.minFrameRate), Self.maxAllowedFrameRate)
    }

    var clampedLoopCount: Int {
        max(0, loopCount)
    }

    /// Computes even-rounded, downscale-only output dimensions preserving aspect ratio.
    func resolvedOutputSize(for sourceSize: CGSize) -> CGSize {
        let srcW = max(2.0, Double(sourceSize.width))
        let srcH = max(2.0, Double(sourceSize.height))
        let limitW = Double(clampedMaxWidth)
        let scale = min(1.0, limitW / srcW)
        let evenW = max(2, Int((srcW * scale).rounded()) & ~1)
        let evenH = max(2, Int((srcH * scale).rounded()) & ~1)
        return CGSize(width: evenW, height: evenH)
    }

    /// Maximum clip duration supported for this configuration, bounded by both
    /// `maxDurationSeconds` and `maxFrameCount / clampedFrameRate`.
    var effectiveMaxDurationSeconds: Double {
        min(Self.maxDurationSeconds, Double(Self.maxFrameCount) / Double(clampedFrameRate))
    }

    /// Returns `true` when `duration` exceeds the maximum GIF export duration for this frame rate.
    func exceedsDurationCap(forDuration duration: Double) -> Bool {
        duration.isFinite && duration > effectiveMaxDurationSeconds + 1e-6
    }

    /// Estimates the number of frames produced for a trimmed clip duration, bounded by `maxFrameCount`.
    func estimatedFrameCount(forDuration duration: Double) -> Int {
        guard duration.isFinite, duration > 0 else { return 0 }
        let raw = Int(ceil(duration * Double(clampedFrameRate)))
        return min(max(1, raw), Self.maxFrameCount)
    }
}
