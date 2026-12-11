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
        var smallest: RecordingExportPresetPlan?
        for fps in readmeGIFFrameRateSteps {
            for width in readmeGIFWidthSteps {
                let gifConfig = RecordingGIFExportConfig(maxWidth: width, frameRate: fps, loopCount: 0)
                let plan = RecordingExportPresetPlan.gif(
                    renderConfig: base,
                    gifConfig: gifConfig,
                    source: source,
                    sizeTargetBytes: readmeGIFSizeTargetBytes
                )
                if plan.fitsSizeTarget { return plan }
                smallest = plan
            }
        }
        // Loops above always run at least once.
        return smallest!
    }
}
