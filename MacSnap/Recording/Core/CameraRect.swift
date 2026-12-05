import CoreGraphics
import Foundation

/// Normalized camera viewport rectangle in top-left video coordinates (`[0, 1] × [0, 1]`).
nonisolated struct CameraRect: Equatable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    static let fullFrame = CameraRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0)

    var center: ZoomFocusPoint {
        ZoomFocusPoint(x: x + width * 0.5, y: y + height * 0.5)
    }

    var zoomLevel: Double {
        width > 0 ? 1.0 / width : 1.0
    }

    /// Constructs a viewport centered at `(centerX, centerY)` with uniform `zoom`, strictly clamped
    /// to `[0, 1] × [0, 1]` so no out-of-frame borders can ever appear.
    static func clamped(centerX: Double, centerY: Double, zoom: Double) -> CameraRect {
        let safeZoom = max(1.0, zoom)
        let span = min(1.0, 1.0 / safeZoom)
        let halfSpan = span * 0.5
        let cx = min(max(centerX, halfSpan), 1.0 - halfSpan)
        let cy = min(max(centerY, halfSpan), 1.0 - halfSpan)
        let originX = min(max(cx - halfSpan, 0.0), 1.0 - span)
        let originY = min(max(cy - halfSpan, 0.0), 1.0 - span)
        return CameraRect(x: originX, y: originY, width: span, height: span)
    }

    /// Linearly interpolates between two camera rects while preserving frame-bounds clamping.
    static func lerp(_ a: CameraRect, _ b: CameraRect, t: Double) -> CameraRect {
        let u = min(max(t, 0.0), 1.0)
        let width = min(max(a.width + (b.width - a.width) * u, 1e-4), 1.0)
        let height = min(max(a.height + (b.height - a.height) * u, 1e-4), 1.0)
        let x = min(max(a.x + (b.x - a.x) * u, 0.0), 1.0 - width)
        let y = min(max(a.y + (b.y - a.y) * u, 0.0), 1.0 - height)
        return CameraRect(x: x, y: y, width: width, height: height)
    }

    /// Top-left pixel rectangle for a video of `videoSize`.
    func pixelRect(for videoSize: CGSize) -> CGRect {
        CGRect(
            x: x * Double(videoSize.width),
            y: y * Double(videoSize.height),
            width: width * Double(videoSize.width),
            height: height * Double(videoSize.height)
        )
    }

    /// Core Image bottom-left pixel crop rectangle for a video of `videoSize`.
    func ciCropRect(for videoSize: CGSize) -> CGRect {
        let srcW = Double(videoSize.width)
        let srcH = Double(videoSize.height)
        let px = x * srcW
        let pw = width * srcW
        let ph = height * srcH
        let pyBottom = srcH - ((y + height) * srcH)
        return CGRect(x: px, y: pyBottom, width: pw, height: ph)
    }
}
