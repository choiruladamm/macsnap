import CoreGraphics
import Foundation

/// Pure geometry for aspect reframing: picks the crop of a target aspect inside the source (or inside
/// the current zoom camera) that keeps the focus in frame and never leaves the source bounds.
/// `RecordingReframeTimeline` bakes the per-frame crop centre that export feeds into `cropRect`.
nonisolated enum RecordingReframeGeometry {
    /// Largest crop of `aspect` (in pixels) inside `container`, centred on `focus` and clamped so it
    /// stays inside `container` and the unit square. `nil` focus centres the crop in `container`.
    ///
    /// When `anchor` is given, the crop is then shifted (as little as possible) so it contains
    /// `anchor` clamped into `container`. The crop always spans the full container in one
    /// dimension, so any anchor inside the container ends up inside the crop.
    ///
    /// All rects are normalized top-left source coordinates, like `CameraRect`.
    static func cropRect(
        sourceSize: CGSize,
        aspect: RecordingExportAspect,
        focus: ZoomFocusPoint?,
        within container: CameraRect = .fullFrame,
        keeping anchor: ZoomFocusPoint? = nil
    ) -> CameraRect {
        let srcW = finitePositive(Double(sourceSize.width))
        let srcH = finitePositive(Double(sourceSize.height))

        let cw = clamp(finiteOr(container.width, 1.0), 1e-4, 1.0)
        let ch = clamp(finiteOr(container.height, 1.0), 1e-4, 1.0)
        let cx = clamp(finiteOr(container.x, 0.0), 0.0, 1.0 - cw)
        let cy = clamp(finiteOr(container.y, 0.0), 0.0, 1.0 - ch)

        let containerPxW = cw * srcW
        let containerPxH = ch * srcH
        var cropPxW = containerPxW
        var cropPxH = containerPxW / aspect.ratio
        if cropPxH > containerPxH {
            cropPxH = containerPxH
            cropPxW = containerPxH * aspect.ratio
        }
        let w = min(cw, cropPxW / srcW)
        let h = min(ch, cropPxH / srcH)

        let fx = finiteOr(focus?.x ?? .nan, cx + cw * 0.5)
        let fy = finiteOr(focus?.y ?? .nan, cy + ch * 0.5)
        var x = clamp(fx - w * 0.5, cx, cx + cw - w)
        var y = clamp(fy - h * 0.5, cy, cy + ch - h)

        if let anchor {
            let ax = clamp(finiteOr(anchor.x, cx + cw * 0.5), cx, cx + cw)
            let ay = clamp(finiteOr(anchor.y, cy + ch * 0.5), cy, cy + ch)
            x = clamp(x, max(cx, ax - w), min(cx + cw - w, ax))
            y = clamp(y, max(cy, ay - h), min(cy + ch - h, ay))
        }
        return CameraRect(x: x, y: y, width: w, height: h)
    }

    /// Even-rounded pixel size of the largest `aspect` crop of the full source frame.
    static func croppedSourceSize(sourceSize: CGSize, aspect: RecordingExportAspect) -> CGSize {
        let rect = cropRect(sourceSize: sourceSize, aspect: aspect, focus: nil)
        let w = rect.width * finitePositive(Double(sourceSize.width))
        let h = rect.height * finitePositive(Double(sourceSize.height))
        return CGSize(width: max(2, Int(w.rounded()) & ~1), height: max(2, Int(h.rounded()) & ~1))
    }

    private static func clamp(_ value: Double, _ lower: Double, _ upper: Double) -> Double {
        min(max(value, lower), max(lower, upper))
    }

    private static func finiteOr(_ value: Double, _ fallback: Double) -> Double {
        value.isFinite ? value : fallback
    }

    private static func finitePositive(_ value: Double) -> Double {
        value.isFinite && value >= 1.0 ? value : 1.0
    }
}
