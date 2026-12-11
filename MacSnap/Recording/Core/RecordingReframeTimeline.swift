import CoreGraphics
import Foundation

/// Per-frame focus for aspect reframing, derived from the zoom plan.
///
/// The crop centre follows an eased copy of the plan's focus (critically damped spring, baked at a
/// fixed rate so lookups are O(1) and deterministic), so it glides instead of jumping. It starts
/// moving one camera transition before a segment begins and returns to the camera centre after it
/// ends; with no zoom the camera centre is the frame centre, so the crop is centred. On top of the
/// easing, every frame's crop is shifted to contain the exact planned focus of the active segment,
/// so the focus never leaves the frame while the zoom camera shows it.
///
/// Built only when an export reframes (`RecordingExportConfig.aspect != nil`).
nonisolated struct RecordingReframeTimeline: Sendable {
    /// Matches the longest camera transition so the crop is in place when the zoom lands.
    static let leadSeconds = ZoomCameraTimeline.maxTransitionDuration
    /// Same feel as the manual-segment camera pan spring.
    static let springOmega = ZoomCameraTimeline.Config.default.panOmega
    /// Once the eased focus is this close to its target (normalized; ~0.5 px at 1920 wide) it snaps,
    /// so the crop stops drifting by sub-pixel amounts and the encoder can skip static frames.
    static let settleThreshold = 0.00025

    let duration: Double
    let sampleRateHz: Double
    private let segments: [ZoomSegment]
    private let easedFocus: [ZoomFocusPoint]

    init(
        duration: Double,
        segments: [ZoomSegment],
        cameraTimeline: ZoomCameraTimeline?,
        sampleRateHz: Double = 60.0
    ) {
        let safeDuration = duration.isFinite ? max(0.0, duration) : 0.0
        let rate = sampleRateHz.isFinite ? max(10.0, sampleRateHz) : 60.0
        self.duration = safeDuration
        self.sampleRateHz = rate
        let sorted = segments.sorted { $0.startTime < $1.startTime }
        self.segments = sorted

        let steps = max(1, Int(ceil(safeDuration * rate)))
        let dt = 1.0 / rate
        var baked: [ZoomFocusPoint] = []
        baked.reserveCapacity(steps + 1)

        func target(at time: Double) -> ZoomFocusPoint {
            if let focus = Self.plannedFocus(in: sorted, at: time) { return focus }
            if let upcoming = sorted.first(where: { $0.startTime > time && $0.startTime <= time + Self.leadSeconds }) {
                return upcoming.focus(at: upcoming.startTime).clampedUnit
            }
            return cameraTimeline?.cameraRect(at: time).center ?? .center
        }

        let start = target(at: 0.0)
        var springX = CriticallyDampedSpring(value: start.x)
        var springY = CriticallyDampedSpring(value: start.y)
        baked.append(start)
        for step in 1...steps {
            let goal = target(at: Double(step) * dt)
            springX.step(toward: goal.x, dt: dt, omega: Self.springOmega)
            springY.step(toward: goal.y, dt: dt, omega: Self.springOmega)
            if abs(springX.value - goal.x) < Self.settleThreshold && abs(springX.velocity) < Self.settleThreshold * Self.springOmega {
                springX = CriticallyDampedSpring(value: goal.x)
            }
            if abs(springY.value - goal.y) < Self.settleThreshold && abs(springY.velocity) < Self.settleThreshold * Self.springOmega {
                springY = CriticallyDampedSpring(value: goal.y)
            }
            baked.append(ZoomFocusPoint(x: springX.value, y: springY.value).clampedUnit)
        }
        self.easedFocus = baked
    }

    /// Exact planned focus of the segment active at `time`, or `nil` between segments.
    func plannedFocus(at time: Double) -> ZoomFocusPoint? {
        Self.plannedFocus(in: segments, at: time)
    }

    /// Eased crop-centre focus at `time` (linear between baked samples).
    func easedFocus(at time: Double) -> ZoomFocusPoint {
        guard easedFocus.count > 1, duration > 0 else { return easedFocus.first ?? .center }
        let exact = min(max(time.isFinite ? time : 0.0, 0.0), duration) * sampleRateHz
        let lower = min(Int(exact), easedFocus.count - 1)
        let upper = min(lower + 1, easedFocus.count - 1)
        let u = exact - Double(lower)
        let a = easedFocus[lower]
        let b = easedFocus[upper]
        return ZoomFocusPoint(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u)
    }

    /// Reframed viewport for one frame: `aspect` crop inside the zoom `camera`, centred on the eased
    /// focus and shifted to contain the exact planned focus.
    func cropRect(
        camera: CameraRect,
        at time: Double,
        sourceSize: CGSize,
        aspect: RecordingExportAspect
    ) -> CameraRect {
        RecordingReframeGeometry.cropRect(
            sourceSize: sourceSize,
            aspect: aspect,
            focus: easedFocus(at: time),
            within: camera,
            keeping: plannedFocus(at: time)
        )
    }

    private static func plannedFocus(in segments: [ZoomSegment], at time: Double) -> ZoomFocusPoint? {
        segments.last { $0.contains(time: time) }?.focus(at: time).clampedUnit
    }
}
