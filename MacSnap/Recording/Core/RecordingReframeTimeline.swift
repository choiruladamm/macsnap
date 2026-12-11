import CoreGraphics
import Foundation

/// Baked per-frame crop path for aspect reframing, derived from the zoom plan and the zoom camera.
///
/// Rules, in priority order:
/// 1. The crop stays inside the zoom camera (and so inside the source).
/// 2. The crop centre never moves faster than the camera's edges plus `maxExtraSpeed` crop widths
///    per sample, so reframing never adds a jump cut the camera itself doesn't make.
/// 3. Wherever the zoom plan's focus is visible in the camera, the crop contains it.
/// 4. Otherwise the crop heads toward the focus (or the camera centre when no segment is active).
///
/// A backward pass computes, for every sample, the crop positions from which all later containment
/// constraints are still reachable under rule 2; the forward pass then picks the preferred position
/// inside that range. So the crop starts moving early enough to meet a keyframe or the next segment,
/// instead of snapping when the focus changes. Only when a focus jump is physically impossible to
/// cover (two focus points visible on consecutive frames, farther apart than the crop plus one
/// step) does rule 2 win and the focus sit outside the crop for the few frames the crop needs to get there.
///
/// Built only when an export reframes (`RecordingExportConfig.aspect != nil`); costs two doubles per sample.
nonisolated struct RecordingReframeTimeline: Sendable {
    /// Extra crop-centre speed allowed beyond camera motion, in crop widths (or heights) per sample.
    static let maxExtraSpeed = 0.02

    let duration: Double
    let sampleRateHz: Double
    private let segments: [ZoomSegment]
    private let centers: [ZoomFocusPoint]

    init(
        duration: Double,
        segments: [ZoomSegment],
        cameraTimeline: ZoomCameraTimeline?,
        sourceSize: CGSize,
        aspect: RecordingExportAspect,
        sampleRateHz: Double = 60.0
    ) {
        let safeDuration = duration.isFinite ? max(0.0, duration) : 0.0
        let rate = sampleRateHz.isFinite ? max(10.0, sampleRateHz) : 60.0
        self.duration = safeDuration
        self.sampleRateHz = rate
        let sorted = segments.sorted { $0.startTime < $1.startTime }
        self.segments = sorted

        let count = max(1, Int(ceil(safeDuration * rate))) + 1
        var cameras = [CameraRect](repeating: .fullFrame, count: count)
        var crops = [CameraRect](repeating: .fullFrame, count: count)
        var focuses = [ZoomFocusPoint?](repeating: nil, count: count)
        var cursor = Self.SegmentCursor(segments: sorted)
        for i in 0..<count {
            let t = Double(i) / rate
            let camera = cameraTimeline?.cameraRect(at: t) ?? .fullFrame
            cameras[i] = camera
            crops[i] = RecordingReframeGeometry.cropRect(sourceSize: sourceSize, aspect: aspect, focus: nil, within: camera)
            focuses[i] = cursor.focus(at: t)
        }

        let xs = Self.bakeAxis(
            count: count,
            cameraMin: { cameras[$0].x }, cameraMax: { cameras[$0].x + cameras[$0].width },
            cropSize: { crops[$0].width }, focus: { focuses[$0]?.x },
            visible: { i in focuses[i].map { Self.contains(cameras[i], $0) } ?? false }
        )
        let ys = Self.bakeAxis(
            count: count,
            cameraMin: { cameras[$0].y }, cameraMax: { cameras[$0].y + cameras[$0].height },
            cropSize: { crops[$0].height }, focus: { focuses[$0]?.y },
            visible: { i in focuses[i].map { Self.contains(cameras[i], $0) } ?? false }
        )
        self.centers = zip(xs, ys).map { ZoomFocusPoint(x: $0, y: $1) }
    }

    /// Exact planned focus of the segment active at `time`, or `nil` between segments.
    func plannedFocus(at time: Double) -> ZoomFocusPoint? {
        var cursor = Self.SegmentCursor(segments: segments)
        return cursor.focus(at: time)
    }

    /// Baked crop centre at `time` (linear between samples).
    func cropCenter(at time: Double) -> ZoomFocusPoint {
        guard centers.count > 1, duration > 0 else { return centers.first ?? .center }
        let exact = min(max(time.isFinite ? time : 0.0, 0.0), duration) * sampleRateHz
        let lower = min(Int(exact), centers.count - 1)
        let upper = min(lower + 1, centers.count - 1)
        let u = exact - Double(lower)
        let a = centers[lower]
        let b = centers[upper]
        return ZoomFocusPoint(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u)
    }

    /// Reframed viewport for one frame: the `aspect` crop inside the zoom `camera` at the baked centre.
    func cropRect(
        camera: CameraRect,
        at time: Double,
        sourceSize: CGSize,
        aspect: RecordingExportAspect
    ) -> CameraRect {
        RecordingReframeGeometry.cropRect(sourceSize: sourceSize, aspect: aspect, focus: cropCenter(at: time), within: camera)
    }

    // MARK: - Baking

    /// One axis of the crop-centre path. Intervals are in normalized source coordinates.
    private static func bakeAxis(
        count: Int,
        cameraMin: (Int) -> Double,
        cameraMax: (Int) -> Double,
        cropSize: (Int) -> Double,
        focus: (Int) -> Double?,
        visible: (Int) -> Bool
    ) -> [Double] {
        // Allowed interval: centre keeps the crop inside the camera, and contains the visible focus.
        func allowed(_ i: Int) -> (Double, Double) {
            let half = cropSize(i) * 0.5
            var lo = cameraMin(i) + half
            var hi = max(lo, cameraMax(i) - half)
            if visible(i), let f = focus(i) {
                lo = max(lo, f - half)
                hi = min(hi, f + half)
            }
            return (lo, max(lo, hi))
        }
        // Max centre step from sample i-1 to i: what the camera edges move, plus the extra allowance.
        func step(_ i: Int) -> Double {
            guard i > 0 else { return .infinity }
            return abs(cameraMin(i) - cameraMin(i - 1)) + abs(cameraMax(i) - cameraMax(i - 1))
                + maxExtraSpeed * cropSize(i)
        }

        // Backward: positions from which every later constraint stays reachable.
        var feasibleLo = [Double](repeating: 0, count: count)
        var feasibleHi = [Double](repeating: 0, count: count)
        (feasibleLo[count - 1], feasibleHi[count - 1]) = allowed(count - 1)
        if count > 1 {
            for i in stride(from: count - 2, through: 0, by: -1) {
                let (lo, hi) = allowed(i)
                let reach = step(i + 1)
                let reachLo = max(lo, feasibleLo[i + 1] - reach)
                let reachHi = min(hi, feasibleHi[i + 1] + reach)
                if reachLo <= reachHi {
                    (feasibleLo[i], feasibleHi[i]) = (reachLo, reachHi)
                } else {
                    // Impossible to cover later: aim as close as allowed, the speed limit wins.
                    let target = reachLo > hi ? hi : lo
                    (feasibleLo[i], feasibleHi[i]) = (target, target)
                }
            }
        }

        // Forward: head for the focus (or camera centre), within reach and the feasible range.
        var centers = [Double](repeating: 0, count: count)
        for i in 0..<count {
            let preferred = focus(i) ?? (cameraMin(i) + cameraMax(i)) * 0.5
            let half = cropSize(i) * 0.5
            let insideLo = cameraMin(i) + half
            let insideHi = max(insideLo, cameraMax(i) - half)
            var value = min(max(preferred, feasibleLo[i]), feasibleHi[i])
            if i > 0 {
                let reach = step(i)
                value = min(max(value, centers[i - 1] - reach), centers[i - 1] + reach)
            }
            centers[i] = min(max(value, insideLo), insideHi)
        }
        return centers
    }

    private static func contains(_ camera: CameraRect, _ point: ZoomFocusPoint) -> Bool {
        point.x >= camera.x && point.x <= camera.x + camera.width
            && point.y >= camera.y && point.y <= camera.y + camera.height
    }

    /// Active-segment lookup for increasing times (O(1) amortized while baking).
    private struct SegmentCursor {
        let segments: [ZoomSegment]
        var started = 0

        mutating func focus(at time: Double) -> ZoomFocusPoint? {
            while started < segments.count, segments[started].startTime <= time { started += 1 }
            // ponytail: checks the last few started segments; overlaps deeper than that don't occur in plans.
            var index = started - 1
            while index >= 0, index >= started - 4 {
                if segments[index].contains(time: time) { return segments[index].focus(at: time).clampedUnit }
                index -= 1
            }
            return nil
        }
    }
}
