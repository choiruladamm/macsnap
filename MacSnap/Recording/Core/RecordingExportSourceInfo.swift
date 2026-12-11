import CoreGraphics
import Foundation

/// Metadata of the clip being exported, as needed to resolve an export preset.
nonisolated struct RecordingExportSourceInfo: Equatable, Sendable {
    var size: CGSize
    /// Recording frame rate (event log target fps, or the track's nominal fps).
    var frameRate: Double
    /// Exported (trimmed) duration in seconds.
    var duration: Double
    var hasAudioTrack: Bool

    var roundedFrameRate: Int {
        frameRate.isFinite ? RecordingExportConfig.clampedFrameRate(Int(frameRate.rounded())) : 60
    }
}
