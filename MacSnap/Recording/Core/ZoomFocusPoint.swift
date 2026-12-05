import CoreGraphics
import Foundation

/// Normalized focal point in video coordinates (`[0, 1] × [0, 1]`, origin at top-left).
///
/// Storing focus in normalized coordinates keeps zoom segments resolution-independent so F8c
/// timeline edits work cleanly across source and downscaled exports.
nonisolated struct ZoomFocusPoint: Codable, Equatable, Hashable, Sendable {
    var x: Double
    var y: Double

    static let center = ZoomFocusPoint(x: 0.5, y: 0.5)

    init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    init(pixelX: Double, pixelY: Double, videoWidth: Double, videoHeight: Double) {
        let nx = videoWidth > 0 ? pixelX / videoWidth : 0.5
        let ny = videoHeight > 0 ? pixelY / videoHeight : 0.5
        self.x = min(max(nx, 0.0), 1.0)
        self.y = min(max(ny, 0.0), 1.0)
    }

    /// Returns a point clamped to `[0, 1] × [0, 1]`.
    var clampedUnit: ZoomFocusPoint {
        ZoomFocusPoint(
            x: min(max(x, 0.0), 1.0),
            y: min(max(y, 0.0), 1.0)
        )
    }

    /// Returns the focus clamped so a viewport at `zoomLevel` stays strictly inside `[0, 1] × [0, 1]`.
    func clamped(forZoomLevel zoomLevel: Double) -> ZoomFocusPoint {
        let safeZoom = max(zoomLevel, 1.0)
        let halfSpan = 0.5 / safeZoom
        return ZoomFocusPoint(
            x: min(max(x, halfSpan), 1.0 - halfSpan),
            y: min(max(y, halfSpan), 1.0 - halfSpan)
        )
    }

    /// Euclidean distance in normalized `[0, 1]` coordinates.
    func distance(to other: ZoomFocusPoint) -> Double {
        hypot(x - other.x, y - other.y)
    }

    func pixelPoint(for videoSize: CGSize) -> CGPoint {
        CGPoint(x: x * Double(videoSize.width), y: y * Double(videoSize.height))
    }
}
