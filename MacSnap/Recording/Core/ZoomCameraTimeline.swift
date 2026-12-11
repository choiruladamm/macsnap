import CoreGraphics
import Foundation

/// Pure, deterministic camera trajectory computed from zoom segments and cursor samples.
///
/// Auto segments (`source != .manual`) execute as a shot-based camera: each shot holds one fixed
/// center and one fixed zoom with zero creeping and no dead-zone follow, joined by decisive
/// quintic smootherstep transitions (`0.45–0.70 s`, longer for longer distance, zoom-out to full frame
/// 1.25× slower). Auto segments are always baked on their own; manual segments (`source == .manual`)
/// are laid on top with a critically damped spring locked to `segment.focus`, then blend back onto the
/// auto timeline, so a manual segment never changes how auto segments outside its range move.
///
/// The trajectory is baked at a fixed internal rate (`sampleRateHz`, default 60 Hz) so random-access
/// evaluation `cameraRect(at:)` is $O(1)$, lock-free `Sendable`, and produces identical frames during
/// out-of-order `AVVideoCompositing` requests or F8c timeline scrubbing.
nonisolated struct ZoomCameraTimeline: Sendable {
    nonisolated struct Config: Equatable, Sendable {
        /// Critically damped spring angular frequency (rad/s) for manual-segment zoom transitions.
        var zoomOmega: Double
        /// Critically damped spring angular frequency (rad/s) for manual-segment camera panning.
        var panOmega: Double
        /// Fixed internal baking rate in Hz.
        var sampleRateHz: Double

        static let `default` = Config(
            zoomOmega: 8.5,
            panOmega: 9.0,
            sampleRateHz: 60.0
        )
    }

    static let minTransitionDuration = 0.45
    static let maxTransitionDuration = 0.70
    /// Zoom-out to full frame runs this much slower than the matching zoom-in.
    static let zoomOutDurationFactor = 1.25
    /// Hard cap on any auto transition, zoom-out included (`maxTransitionDuration * zoomOutDurationFactor`).
    static let maxZoomOutTransitionDuration = maxTransitionDuration * zoomOutDurationFactor
    /// How long the camera blends from a manual segment's spring back onto the auto timeline.
    static let manualReleaseSeconds = 0.5

    private struct CameraPose: Equatable {
        var x: Double
        var y: Double
        var scale: Double

        static let fullFrame = CameraPose(x: 0.5, y: 0.5, scale: 1.0)

        var center: ZoomFocusPoint {
            ZoomFocusPoint(x: x, y: y)
        }

        var zoom: Double {
            scale > 1e-6 ? (1.0 / scale) : 1.0
        }

        init(x: Double, y: Double, scale: Double) {
            let safeScale = min(max(scale.isFinite ? scale : 1.0, 0.1), 1.0)
            let halfSpan = safeScale * 0.5
            let safeX = x.isFinite ? min(max(x, halfSpan), 1.0 - halfSpan) : 0.5
            let safeY = y.isFinite ? min(max(y, halfSpan), 1.0 - halfSpan) : 0.5
            self.x = safeX
            self.y = safeY
            self.scale = safeScale
        }

        init(center: ZoomFocusPoint, zoom: Double) {
            let safeZoom = zoom.isFinite ? max(1.0, zoom) : 1.0
            let clampedCenter = center.clamped(forZoomLevel: safeZoom)
            self.init(x: clampedCenter.x, y: clampedCenter.y, scale: 1.0 / safeZoom)
        }

        func isEffectivelyEqual(to other: CameraPose) -> Bool {
            hypot(x - other.x, y - other.y) < 1e-4 && abs(zoom - other.zoom) < 1e-4
        }

        static func lerp(_ a: CameraPose, _ b: CameraPose, progress p: Double) -> CameraPose {
            let u = min(max(p, 0.0), 1.0)
            return CameraPose(
                x: a.x + (b.x - a.x) * u,
                y: a.y + (b.y - a.y) * u,
                scale: a.scale + (b.scale - a.scale) * u
            )
        }
    }

    /// Quintic smootherstep: monotonic on [0, 1], zero first and second derivatives at both ends.
    private static func smootherstep(_ x: Double) -> Double {
        let u = min(max(x, 0.0), 1.0)
        return u * u * u * (u * (u * 6.0 - 15.0) + 10.0)
    }

    private struct ShotCut {
        let time: Double
        let target: CameraPose
    }

    private struct ActiveTransition {
        let startTime: Double
        let duration: Double
        let from: CameraPose
        let to: CameraPose

        func evaluate(at time: Double) -> CameraPose {
            guard duration > 1e-6 else { return to }
            let u = min(max((time - startTime) / duration, 0.0), 1.0)
            // Pose lerps center and viewport span (`scale = 1/zoom`), so the rect's corners travel in
            // straight lines; quintic smootherstep gives zero velocity and acceleration at both ends.
            return CameraPose.lerp(from, to, progress: ZoomCameraTimeline.smootherstep(u))
        }
    }

    /// Camera rect at `time` for one auto-shot cut (`from` until `cutTime`, eased transition, then `to`),
    /// using the exact curve the baked timeline uses so the planner can score cut timing offline.
    static func shotCutRect(
        at time: Double,
        cutTime: Double,
        fromCenter: ZoomFocusPoint,
        fromZoom: Double,
        toCenter: ZoomFocusPoint,
        toZoom: Double
    ) -> CameraRect {
        let transition = ActiveTransition(
            startTime: cutTime,
            duration: transitionDuration(fromCenter: fromCenter, fromZoom: fromZoom, toCenter: toCenter, toZoom: toZoom),
            from: CameraPose(center: fromCenter, zoom: fromZoom),
            to: CameraPose(center: toCenter, zoom: toZoom)
        )
        let pose = transition.evaluate(at: time)
        return CameraRect.clamped(centerX: pose.x, centerY: pose.y, zoom: pose.zoom)
    }

    /// Computes the decisive transition duration (`0.45–0.70 s`, longer for longer distance;
    /// zoom-out to full frame is `zoomOutDurationFactor` slower, at most `maxZoomOutTransitionDuration`)
    /// shared by `ZoomPlanner` (for predictive cut timing) and `ZoomCameraTimeline` (for baking).
    static func transitionDuration(
        fromCenter: ZoomFocusPoint,
        fromZoom: Double,
        toCenter: ZoomFocusPoint,
        toZoom: Double
    ) -> Double {
        let safeFromZoom = fromZoom.isFinite ? max(1.0, fromZoom) : 1.0
        let safeToZoom = toZoom.isFinite ? max(1.0, toZoom) : 1.0
        let clampedFrom = fromCenter.clamped(forZoomLevel: safeFromZoom)
        let clampedTo = toCenter.clamped(forZoomLevel: safeToZoom)
        let panDistance = clampedFrom.distance(to: clampedTo)
        let zoomDelta = abs(safeToZoom - safeFromZoom)
        let magnitude = max(panDistance, zoomDelta * 0.42)
        let normalized = min(max(magnitude / 0.65, 0.0), 1.0)
        let base = minTransitionDuration + normalized * (maxTransitionDuration - minTransitionDuration)
        let isZoomOutToFullFrame = safeToZoom <= 1.0 + 1e-6 && safeFromZoom > 1.0 + 1e-6
        return isZoomOutToFullFrame ? min(base * zoomOutDurationFactor, maxZoomOutTransitionDuration) : base
    }

    let duration: Double
    let sampleRateHz: Double
    private let bakedRects: [CameraRect]

    init(
        duration: Double,
        videoSize: CGSize,
        segments: [ZoomSegment],
        cursorSamples: [RecordingEventLog.CursorSample],
        config: Config = .default
    ) {
        let safeDuration = duration.isFinite ? max(0.0, duration) : 0.0
        let rate = config.sampleRateHz.isFinite ? max(10.0, config.sampleRateHz) : 60.0
        self.duration = safeDuration
        self.sampleRateHz = rate

        let sortedSegments = segments.sorted { lhs, rhs in
            if lhs.startTime != rhs.startTime {
                lhs.startTime < rhs.startTime
            } else {
                lhs.endTime < rhs.endTime
            }
        }

        let totalSteps = max(1, Int(ceil(safeDuration * rate)))
        let dt = 1.0 / rate
        let adjacencyTolerance = dt + 1e-6

        let autoSegments = sortedSegments.filter { $0.source != .manual }
        let manualSegments = sortedSegments.filter { $0.source == .manual }
        var poses = Self.bakeAutoShotTimeline(
            segments: autoSegments,
            duration: safeDuration,
            totalSteps: totalSteps,
            dt: dt,
            adjacencyTolerance: adjacencyTolerance
        )
        if !manualSegments.isEmpty {
            poses = Self.overlayManualSegments(
                manualSegments,
                on: poses,
                duration: safeDuration,
                dt: dt,
                adjacencyTolerance: adjacencyTolerance,
                config: config
            )
        }
        self.bakedRects = poses.map { CameraRect.clamped(centerX: $0.x, centerY: $0.y, zoom: $0.zoom) }
    }

    private static func extractShotCuts(
        from segments: [ZoomSegment],
        adjacencyTolerance: Double
    ) -> [ShotCut] {
        var rawCuts: [ShotCut] = []
        rawCuts.reserveCapacity(segments.count * 3)

        for idx in segments.indices {
            let segment = segments[idx]
            let startZoom = segment.targetZoomLevel(at: segment.startTime)
            let startFocus = segment.focus(at: segment.startTime)
            rawCuts.append(
                ShotCut(
                    time: max(0.0, segment.startTime),
                    target: CameraPose(center: startFocus, zoom: startZoom)
                )
            )

            for kf in segment.focusKeyframes {
                guard kf.time.isFinite,
                      kf.time > segment.startTime + 1e-6,
                      kf.time <= segment.endTime + 1e-6 else {
                    continue
                }
                let kfZoom: Double
                if let factor = kf.zoomFactor, factor.isFinite {
                    kfZoom = max(1.0, segment.zoomLevel * min(max(factor, 0.1), 1.0))
                } else {
                    kfZoom = max(1.0, segment.zoomLevel)
                }
                rawCuts.append(
                    ShotCut(
                        time: kf.time,
                        target: CameraPose(center: kf.focus, zoom: kfZoom)
                    )
                )
            }

            let nextAdjacent = idx + 1 < segments.count
                && (segments[idx + 1].startTime - segment.endTime) <= adjacencyTolerance
            if !nextAdjacent {
                rawCuts.append(ShotCut(time: max(0.0, segment.endTime), target: .fullFrame))
            }
        }

        // Collapse simultaneous cuts (keep latest target at the same timestamp) and drop no-op cuts.
        var coalesced: [ShotCut] = []
        coalesced.reserveCapacity(rawCuts.count)
        for cut in rawCuts {
            if let last = coalesced.last, abs(cut.time - last.time) <= 1e-6 {
                coalesced[coalesced.count - 1] = cut
            } else {
                coalesced.append(cut)
            }
        }

        var deduped: [ShotCut] = []
        deduped.reserveCapacity(coalesced.count)
        var currentTarget = CameraPose.fullFrame
        for cut in coalesced {
            if !cut.target.isEffectivelyEqual(to: currentTarget) {
                deduped.append(cut)
                currentTarget = cut.target
            }
        }
        return deduped
    }

    /// Schedules auto shot cuts as non-overlapping transitions. Every transition starts from the
    /// settled previous shot and runs its full `transitionDuration` (never shorter than
    /// `minTransitionDuration`), so `shotCutRect` reproduces the baked curve exactly.
    /// A cut that arrives while the previous transition is still running waits until it settles;
    /// if a later cut is also due by then, the waiting cut is superseded and dropped.
    static func scheduledAutoTransitions(
        segments: [ZoomSegment],
        adjacencyTolerance: Double = 1.0 / 60.0 + 1e-6
    ) -> [(start: Double, duration: Double)] {
        let auto = segments.filter { $0.source != .manual }.sorted { $0.startTime < $1.startTime }
        return scheduleShotTransitions(cuts: extractShotCuts(from: auto, adjacencyTolerance: adjacencyTolerance))
            .map { ($0.startTime, $0.duration) }
    }

    private static func scheduleShotTransitions(cuts: [ShotCut]) -> [ActiveTransition] {
        var transitions: [ActiveTransition] = []
        transitions.reserveCapacity(cuts.count)
        var pose = CameraPose.fullFrame
        var settledAt = 0.0
        for (index, cut) in cuts.enumerated() {
            let start = max(cut.time, settledAt)
            if start > cut.time + 1e-9, index + 1 < cuts.count, cuts[index + 1].time <= start + 1e-9 {
                continue
            }
            guard !cut.target.isEffectivelyEqual(to: pose) else { continue }
            let duration = transitionDuration(
                fromCenter: pose.center,
                fromZoom: pose.zoom,
                toCenter: cut.target.center,
                toZoom: cut.target.zoom
            )
            transitions.append(ActiveTransition(startTime: start, duration: duration, from: pose, to: cut.target))
            pose = cut.target
            settledAt = start + duration
        }
        return transitions
    }

    private static func bakeAutoShotTimeline(
        segments: [ZoomSegment],
        duration: Double,
        totalSteps: Int,
        dt: Double,
        adjacencyTolerance: Double
    ) -> [CameraPose] {
        let transitions = scheduleShotTransitions(
            cuts: extractShotCuts(from: segments, adjacencyTolerance: adjacencyTolerance)
        )

        var poses: [CameraPose] = []
        poses.reserveCapacity(totalSteps + 1)
        var index = -1
        for step in 0...totalSteps {
            let t = min(Double(step) * dt, duration)
            while index + 1 < transitions.count && transitions[index + 1].startTime <= t + 1e-9 {
                index += 1
            }
            poses.append(index >= 0 ? transitions[index].evaluate(at: t) : .fullFrame)
        }
        return poses
    }

    /// Manual segments ride a critically damped spring on top of the auto timeline. Outside a manual
    /// segment (and its `manualReleaseSeconds` blend back) the auto poses pass through untouched,
    /// so adding a manual segment never changes how auto segments elsewhere move.
    private static func overlayManualSegments(
        _ manual: [ZoomSegment],
        on autoPoses: [CameraPose],
        duration: Double,
        dt: Double,
        adjacencyTolerance: Double,
        config: Config
    ) -> [CameraPose] {
        var poses = autoPoses
        var scaleSpring = CriticallyDampedSpring(value: 1.0)
        var centerXSpring = CriticallyDampedSpring(value: 0.5)
        var centerYSpring = CriticallyDampedSpring(value: 0.5)
        var inSpring = false
        var releaseStart: Double?
        var lastManualEnd = 0.0
        var cursor = 0

        for step in poses.indices {
            let t = min(Double(step) * dt, duration)
            while cursor < manual.count && manual[cursor].endTime < t {
                cursor += 1
            }
            let active: ZoomSegment?
            if cursor < manual.count, manual[cursor].contains(time: t) {
                active = manual[cursor]
            } else if cursor > 0, cursor < manual.count,
                      manual[cursor].startTime - manual[cursor - 1].endTime <= adjacencyTolerance,
                      t >= manual[cursor - 1].endTime {
                active = manual[cursor]
            } else {
                active = nil
            }

            let target: CameraPose
            if let segment = active {
                if !inSpring {
                    let from = step > 0 ? poses[step - 1] : autoPoses[step]
                    scaleSpring = CriticallyDampedSpring(value: from.scale, velocity: 0.0)
                    centerXSpring = CriticallyDampedSpring(value: from.x, velocity: 0.0)
                    centerYSpring = CriticallyDampedSpring(value: from.y, velocity: 0.0)
                    inSpring = true
                }
                releaseStart = nil
                lastManualEnd = segment.endTime
                let rawZoom = segment.targetZoomLevel(at: t)
                target = CameraPose(center: segment.focus(at: t), zoom: rawZoom.isFinite ? max(1.0, rawZoom) : 1.0)
            } else if inSpring {
                // The blend runs from the manual segment's end, so auto poses are untouched after end + release.
                let releaseFrom = releaseStart ?? min(t, lastManualEnd)
                releaseStart = releaseFrom
                let u = (t - releaseFrom) / manualReleaseSeconds
                if u >= 1.0 {
                    inSpring = false
                    releaseStart = nil
                    continue
                }
                target = autoPoses[step]
            } else {
                continue
            }

            if step > 0 {
                scaleSpring.step(toward: target.scale, dt: dt, omega: config.zoomOmega)
                centerXSpring.step(toward: target.x, dt: dt, omega: config.panOmega)
                centerYSpring.step(toward: target.y, dt: dt, omega: config.panOmega)
            }
            let springPose = CameraPose(x: centerXSpring.value, y: centerYSpring.value, scale: scaleSpring.value)
            if let releaseFrom = releaseStart {
                let w = smootherstep((t - releaseFrom) / manualReleaseSeconds)
                poses[step] = CameraPose.lerp(springPose, autoPoses[step], progress: w)
            } else {
                poses[step] = springPose
            }
        }
        return poses
    }

    /// Evaluates the camera viewport rectangle at `time` (seconds on the video timeline).
    func cameraRect(at time: Double) -> CameraRect {
        guard !bakedRects.isEmpty else { return .fullFrame }
        guard duration > 0, bakedRects.count > 1 else { return bakedRects[0] }

        let safeTime = time.isFinite ? time : 0.0
        let clampedTime = min(max(safeTime, 0.0), duration)
        let exactIndex = clampedTime * sampleRateHz
        let lowerIndex = min(max(Int(floor(exactIndex)), 0), bakedRects.count - 1)
        let upperIndex = min(lowerIndex + 1, bakedRects.count - 1)
        if lowerIndex == upperIndex {
            return bakedRects[lowerIndex]
        }
        let fraction = exactIndex - Double(lowerIndex)
        return CameraRect.lerp(bakedRects[lowerIndex], bakedRects[upperIndex], t: fraction)
    }
}
