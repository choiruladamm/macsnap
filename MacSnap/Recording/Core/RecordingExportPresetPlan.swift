import CoreGraphics
import Foundation

/// Concrete export settings and size estimate an export preset resolves to for one clip.
///
/// UI note: check both `fitsSizeTarget` and `exceedsGIFDurationCap`. They are independent and can
/// fail together (e.g. a 300 s 3440×1440 clip as README GIF): the size target is a soft warning,
/// the GIF duration cap makes `RecordingGIFExporter` throw.
nonisolated struct RecordingExportPresetPlan: Equatable, Sendable {
    var format: RecordingExportFormat
    /// Render settings: the MP4 exporter's `config`, or the GIF exporter's `renderConfig`.
    var renderConfig: RecordingExportConfig
    /// GIF settings; `nil` for MP4.
    var gifConfig: RecordingGIFExportConfig?
    var outputSize: CGSize
    var frameRate: Int
    var estimatedBytes: Int64
    /// Size the preset aims to stay under, if any.
    var sizeTargetBytes: Int64?
    /// Soft clip-length hint (e.g. social platforms), if any.
    var durationHintSeconds: Double?
    var duration: Double

    /// `true` when there is no size target or the estimate is within it.
    var fitsSizeTarget: Bool {
        sizeTargetBytes.map { estimatedBytes <= $0 } ?? true
    }

    /// `true` when the clip is longer than the preset's duration hint.
    var exceedsDurationHint: Bool {
        durationHintSeconds.map { duration > $0 + 1e-6 } ?? false
    }

    /// `true` when a GIF plan is longer than the GIF exporter accepts (the exporter would throw).
    var exceedsGIFDurationCap: Bool {
        gifConfig?.exceedsDurationCap(forDuration: duration) ?? false
    }

    /// MP4 plan for `renderConfig` on `source`.
    static func mp4(
        renderConfig: RecordingExportConfig,
        source: RecordingExportSourceInfo,
        durationHintSeconds: Double? = nil
    ) -> RecordingExportPresetPlan {
        let outputSize = renderConfig.resolvedOutputSize(for: source.size)
        let frameRate = renderConfig.resolvedFrameRateOverride.map { Int($0) } ?? source.roundedFrameRate
        return RecordingExportPresetPlan(
            format: .mp4,
            renderConfig: renderConfig,
            gifConfig: nil,
            outputSize: outputSize,
            frameRate: frameRate,
            estimatedBytes: RecordingExportSizeEstimator.estimatedMP4Bytes(
                codec: renderConfig.codec,
                outputSize: outputSize,
                frameRate: Double(frameRate),
                duration: source.duration,
                hasAudioTrack: source.hasAudioTrack
            ),
            sizeTargetBytes: nil,
            durationHintSeconds: durationHintSeconds,
            duration: source.duration
        )
    }

    /// GIF plan for `gifConfig` on `source`. GIF frames keep source framing and use the GIF fps, so
    /// the render config's aspect and frame rate overrides are cleared.
    static func gif(
        renderConfig: RecordingExportConfig,
        gifConfig: RecordingGIFExportConfig,
        source: RecordingExportSourceInfo,
        sizeTargetBytes: Int64? = nil
    ) -> RecordingExportPresetPlan {
        var render = renderConfig
        render.aspect = nil
        render.frameRate = nil
        return RecordingExportPresetPlan(
            format: .gif,
            renderConfig: render,
            gifConfig: gifConfig,
            outputSize: gifConfig.resolvedOutputSize(for: source.size),
            frameRate: gifConfig.clampedFrameRate,
            estimatedBytes: RecordingExportSizeEstimator.estimatedGIFBytes(
                config: gifConfig,
                sourceSize: source.size,
                duration: source.duration
            ),
            sizeTargetBytes: sizeTargetBytes,
            durationHintSeconds: nil,
            duration: source.duration
        )
    }
}
