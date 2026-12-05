import CoreGraphics
import Foundation

/// Full configuration bundle for auto-zoom planning, cursor redraw, frame styling, and export encoding.
nonisolated struct RecordingExportConfig: Codable, Equatable, Sendable {
    var codec: RecordingExportCodec
    var resolution: RecordingExportResolution
    var autoZoomEnabled: Bool
    var plannerConfig: ZoomPlannerConfig
    var cursorStyle: RecordingCursorStyle
    var frameStyle: RecordingFrameStyle

    static let `default` = RecordingExportConfig(
        codec: .h264,
        resolution: .source,
        autoZoomEnabled: true,
        plannerConfig: .default,
        cursorStyle: .default,
        frameStyle: .none
    )

    func resolvedOutputSize(for sourceSize: CGSize) -> CGSize {
        resolution.outputSize(for: sourceSize)
    }
}
