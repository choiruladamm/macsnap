import CoreGraphics
import Foundation

/// One-click built-in export presets for where the recording is going.
nonisolated enum RecordingExportPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case social
    case readmeGIF
    case productDemo
    case original

    var id: String { rawValue }

    var title: String {
        switch self {
        case .social: "Social"
        case .readmeGIF: "README GIF"
        case .productDemo: "Product demo"
        case .original: "Original"
        }
    }

    static let socialDurationHintSeconds = 120.0
    static let readmeGIFMaxWidth = 800
    static let readmeGIFFrameRate = 15
    static let readmeGIFSizeTargetBytes: Int64 = 10_000_000
    static let productDemoFrameRate = 60

    /// README GIF fallbacks tried in order until the estimate fits: width drops first (down to 480 px),
    /// then fps (down to 10), so text stays readable as long as possible.
    static let readmeGIFFrameRateSteps = [15, 12, 10]
    static let readmeGIFWidthSteps = [800, 720, 640, 560, 480]

    /// Resolves this preset to concrete export settings for `source`.
    ///
    /// - Parameters:
    ///   - base: The user's current render settings; presets keep its zoom, cursor, frame style and
    ///     shortcut options and override only the encoding/framing that defines the preset.
    ///   - socialAspect: Framing used by `.social`; `nil` picks `RecordingExportAspect.socialDefault(for:)`
    ///     (16:9 for landscape sources, 1:1 for portrait).
    func resolve(
        source: RecordingExportSourceInfo,
        base: RecordingExportConfig = .default,
        socialAspect: RecordingExportAspect? = nil
    ) -> RecordingExportPresetPlan {
        switch self {
        case .social:
            var config = base
            config.codec = .h264
            config.resolution = .p1080
            config.frameRate = nil
            config.aspect = socialAspect ?? .socialDefault(for: source.size)
            return .mp4(
                renderConfig: config,
                source: source,
                durationHintSeconds: Self.socialDurationHintSeconds
            )
        case .readmeGIF:
            return Self.resolveReadmeGIF(source: source, base: base)
        case .productDemo:
            var config = base
            config.codec = .h264
            config.resolution = .source
            config.frameRate = Self.productDemoFrameRate
            config.aspect = nil
            return .mp4(renderConfig: config, source: source)
        case .original:
            // Original means "as recorded": always source resolution and fps, even when the user's
            // current settings say 1080p. The user's codec and look settings are kept.
            var config = base
            config.resolution = .source
            config.frameRate = nil
            config.aspect = nil
            return .mp4(renderConfig: config, source: source)
        }
    }

    /// First README GIF candidate whose estimate fits the 10 MB target; when none fits, the smallest
    /// candidate is returned with `fitsSizeTarget == false`.
    private static func resolveReadmeGIF(
        source: RecordingExportSourceInfo,
        base: RecordingExportConfig
    ) -> RecordingExportPresetPlan {
        // GIF frames keep source framing at the GIF fps; MP4-only overrides would pillarbox.
        var render = base
        render.aspect = nil
        render.frameRate = nil
        func plan(width: Int, fps: Int) -> RecordingExportPresetPlan {
            .gif(
                renderConfig: render,
                gifConfig: RecordingGIFExportConfig(maxWidth: width, frameRate: fps, loopCount: 0),
                source: source,
                sizeTargetBytes: readmeGIFSizeTargetBytes
            )
        }
        for fps in readmeGIFFrameRateSteps {
            for width in readmeGIFWidthSteps {
                let candidate = plan(width: width, fps: fps)
                if candidate.fitsSizeTarget { return candidate }
            }
        }
        return plan(width: readmeGIFWidthSteps.last ?? RecordingGIFExportConfig.minWidth, fps: readmeGIFFrameRateSteps.last ?? 10)
    }
}
