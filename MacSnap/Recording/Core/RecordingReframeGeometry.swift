import CoreGraphics
import Foundation

/// Pure geometry for aspect reframing: picks the crop of a target aspect inside the source (or inside
/// the current zoom camera) that keeps the focus in frame and never leaves the source bounds.
nonisolated enum RecordingReframeGeometry {
    /// Largest crop of `aspect` (in pixels) inside `container`, centred on `focus` and clamped so it
    /// stays inside `container` and the unit square. `nil` focus centres the crop in `container`.
    ///
    /// All rects are normalized top-left source coordinates, like `CameraRect`.
    static func cropRect(
        sourceSize: CGSize,
        aspect: RecordingExportAspect,
        focus: ZoomFocusPoint?,
        within container: CameraRect = .fullFrame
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
        let x = clamp(fx - w * 0.5, cx, cx + cw - w)
        let y = clamp(fy - h * 0.5, cy, cy + ch - h)
        return CameraRect(x: x, y: y, width: w, height: h)
    }

    /// Reframes the zoom camera viewport at one frame to `aspect`.
    ///
    /// Full-frame camera (no zoom) gives a centre crop. A zoomed camera centres the crop on the zoom
    /// focus; when the camera is pinned against a source edge (focus near that edge) the crop slides
    /// toward the same edge, so the focus stays in frame. Depends only on the smoothed camera rect, so
    /// the crop moves as smoothly as the camera does.
    static func reframedCamera(
        _ camera: CameraRect,
        sourceSize: CGSize,
        aspect: RecordingExportAspect
    ) -> CameraRect {
        cropRect(sourceSize: sourceSize, aspect: aspect, focus: estimatedFocus(in: camera), within: camera)
    }

    /// Point at the same relative position inside `camera` as `camera` sits inside the frame.
    ///
    /// ponytail: estimates focus from the camera rect alone; the focus is guaranteed inside the crop
    /// while the crop spans at least half the camera (1:1 on sources up to 2:1, 16:9 on sources wider
    /// than 8:9). Pass the planner's focus through the render plan if ultrawide 1:1 needs it.
    static func estimatedFocus(in camera: CameraRect) -> ZoomFocusPoint {
        func axis(_ origin: Double, _ span: Double) -> Double {
            let safeSpan = clamp(finiteOr(span, 1.0), 1e-4, 1.0)
            let safeOrigin = clamp(finiteOr(origin, 0.0), 0.0, 1.0 - safeSpan)
            let slack = 1.0 - safeSpan
            let u = slack > 1e-6 ? safeOrigin / slack : 0.5
            return safeOrigin + u * safeSpan
        }
        return ZoomFocusPoint(x: axis(camera.x, camera.width), y: axis(camera.y, camera.height))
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
