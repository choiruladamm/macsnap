import CoreGraphics
import Foundation

/// Full configuration bundle for auto-zoom planning, cursor redraw, frame styling, shortcut overlay, and export encoding.
nonisolated struct RecordingExportConfig: Codable, Equatable, Sendable {
    var codec: RecordingExportCodec
    var resolution: RecordingExportResolution
    var autoZoomEnabled: Bool
    var plannerConfig: ZoomPlannerConfig
    var cursorStyle: RecordingCursorStyle
    var frameStyle: RecordingFrameStyle
    /// Whether to draw recorded keyboard shortcuts in the exported output (no-op when `.events.json` has none).
    var showKeyboardShortcuts: Bool
    /// Output frame rate override; `nil` keeps the recording's own frame rate.
    var frameRate: Int?
    /// Output aspect reframing; `nil` keeps the source framing.
    var aspect: RecordingExportAspect?

    static let `default` = RecordingExportConfig(
        codec: .h264,
        resolution: .source,
        autoZoomEnabled: true,
        plannerConfig: .default,
        cursorStyle: .default,
        frameStyle: .none,
        showKeyboardShortcuts: true
    )

    init(
        codec: RecordingExportCodec,
        resolution: RecordingExportResolution,
        autoZoomEnabled: Bool,
        plannerConfig: ZoomPlannerConfig,
        cursorStyle: RecordingCursorStyle,
        frameStyle: RecordingFrameStyle,
        showKeyboardShortcuts: Bool = true,
        frameRate: Int? = nil,
        aspect: RecordingExportAspect? = nil
    ) {
        self.codec = codec
        self.resolution = resolution
        self.autoZoomEnabled = autoZoomEnabled
        self.plannerConfig = plannerConfig
        self.cursorStyle = cursorStyle
        self.frameStyle = frameStyle
        self.showKeyboardShortcuts = showKeyboardShortcuts
        self.frameRate = frameRate
        self.aspect = aspect
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.codec = try container.decode(RecordingExportCodec.self, forKey: .codec)
        self.resolution = try container.decode(RecordingExportResolution.self, forKey: .resolution)
        self.autoZoomEnabled = try container.decode(Bool.self, forKey: .autoZoomEnabled)
        self.plannerConfig = try container.decode(ZoomPlannerConfig.self, forKey: .plannerConfig)
        self.cursorStyle = try container.decode(RecordingCursorStyle.self, forKey: .cursorStyle)
        self.frameStyle = try container.decode(RecordingFrameStyle.self, forKey: .frameStyle)
        self.showKeyboardShortcuts = try container.decodeIfPresent(Bool.self, forKey: .showKeyboardShortcuts) ?? true
        self.frameRate = try container.decodeIfPresent(Int.self, forKey: .frameRate)
        self.aspect = try container.decodeIfPresent(RecordingExportAspect.self, forKey: .aspect)
    }

    /// Frame rates export accepts; the render plan ignores overrides at or below 1 fps.
    static let supportedFrameRates = 2...120

    /// Clamps `fps` into `supportedFrameRates`.
    static func clampedFrameRate(_ fps: Int) -> Int {
        min(max(fps, supportedFrameRates.lowerBound), supportedFrameRates.upperBound)
    }

    /// Output frame rate override clamped to `supportedFrameRates`, or `nil` for the source rate.
    var resolvedFrameRateOverride: Double? {
        frameRate.map { Double(Self.clampedFrameRate($0)) }
    }

    func resolvedOutputSize(for sourceSize: CGSize) -> CGSize {
        guard let aspect else { return resolution.outputSize(for: sourceSize) }
        return resolution.outputSize(
            for: RecordingReframeGeometry.croppedSourceSize(sourceSize: sourceSize, aspect: aspect)
        )
    }
}
