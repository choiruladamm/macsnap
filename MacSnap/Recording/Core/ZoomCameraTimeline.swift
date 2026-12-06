import CoreGraphics
import Foundation

/// Pure, deterministic camera trajectory computed from zoom segments and cursor samples.
///
/// Auto segments (`source != .manual`) execute as a shot-based camera: each shot holds one fixed
/// center and one fixed zoom with zero creeping and no dead-zone follow, joined by decisive
/// monotonic ease-in-out transitions (`0.45–0.70 s`, longer for longer distance). Manual segments
/// (`source == .manual`) keep their critically damped spring behaviour locked to `segment.focus`.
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
        /// Retained for backward compatibility; auto segments no longer use dead-zone follow.
        var deadZoneHalfFraction: Double
        /// Fixed internal baking rate in Hz.
        var sampleRateHz: Double

        static let `default` = Config(
            zoomOmega: 8.5,
            panOmega: 9.0,
            deadZoneHalfFraction: 0.24,
            sampleRateHz: 60.0
        )
    }

    static let minTransitionDuration = 0.45
    static let maxTransitionDuration = 0.70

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
            // Cubic Hermite ease-in-out: zero velocity at endpoints, strictly monotonic, zero overshoot.
            let p = u * u * (3.0 - 2.0 * u)
            return CameraPose.lerp(from, to, progress: p)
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

    /// Computes the decisive transition duration (`0.45–0.70 s`, longer for longer distance)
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
        return minTransitionDuration + normalized * (maxTransitionDuration - minTransitionDuration)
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

        let hasManualSegments = sortedSegments.contains { $0.source == .manual }
        if !hasManualSegments {
            self.bakedRects = Self.bakeAutoShotTimeline(
                segments: sortedSegments,
                duration: safeDuration,
                totalSteps: totalSteps,
                dt: dt,
                adjacencyTolerance: adjacencyTolerance
            )
            return
        }

        self.bakedRects = Self.bakeMixedTimeline(
            segments: sortedSegments,
            duration: safeDuration,
            totalSteps: totalSteps,
            dt: dt,
            adjacencyTolerance: adjacencyTolerance,
            config: config
        )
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

    private static func bakeAutoShotTimeline(
        segments: [ZoomSegment],
        duration: Double,
        totalSteps: Int,
        dt: Double,
        adjacencyTolerance: Double
    ) -> [CameraRect] {
        let cuts = extractShotCuts(from: segments, adjacencyTolerance: adjacencyTolerance)

        var rects: [CameraRect] = []
        rects.reserveCapacity(totalSteps + 1)

        var currentPose = CameraPose.fullFrame
        var activeTransition: ActiveTransition?
        var cutIndex = 0

        for step in 0...totalSteps {
            let t = min(Double(step) * dt, duration)

            // Apply any shot cuts whose timestamp has been reached at or before `t`.
            while cutIndex < cuts.count && cuts[cutIndex].time <= t + 1e-9 {
                let cut = cuts[cutIndex]
                let poseAtCut = activeTransition?.evaluate(at: cut.time) ?? currentPose
                let rawDuration = transitionDuration(
                    fromCenter: poseAtCut.center,
                    fromZoom: poseAtCut.zoom,
                    toCenter: cut.target.center,
                    toZoom: cut.target.zoom
                )
                let clampedDuration: Double
                if cutIndex + 1 < cuts.count {
                    let available = cuts[cutIndex + 1].time - cut.time
                    clampedDuration = min(rawDuration, max(0.05, available))
                } else {
                    clampedDuration = rawDuration
                }
                activeTransition = ActiveTransition(
                    startTime: cut.time,
                    duration: clampedDuration,
                    from: poseAtCut,
                    to: cut.target
                )
                currentPose = poseAtCut
                cutIndex += 1
            }

            if let transition = activeTransition {
                let evaluated = transition.evaluate(at: t)
                currentPose = evaluated
                if t >= transition.startTime + transition.duration - 1e-9 {
                    currentPose = transition.to
                    activeTransition = nil
                }
            }

            rects.append(CameraRect.clamped(centerX: currentPose.x, centerY: currentPose.y, zoom: currentPose.zoom))
        }

        return rects
    }

    private static func bakeMixedTimeline(
        segments: [ZoomSegment],
        duration: Double,
        totalSteps: Int,
        dt: Double,
        adjacencyTolerance: Double,
        config: Config
    ) -> [CameraRect] {
        var rects: [CameraRect] = []
        rects.reserveCapacity(totalSteps + 1)

        var scaleSpring = CriticallyDampedSpring(value: 1.0)
        var centerXSpring = CriticallyDampedSpring(value: 0.5)
        var centerYSpring = CriticallyDampedSpring(value: 0.5)

        var currentPose = CameraPose.fullFrame
        var activeTransition: ActiveTransition?
        var lastAutoTarget = CameraPose.fullFrame
        var useSpringMode = false
        var segmentCursor = 0

        for step in 0...totalSteps {
            let t = min(Double(step) * dt, duration)

            while segmentCursor < segments.count && segments[segmentCursor].endTime < t {
                segmentCursor += 1
            }

            let activeSegment: ZoomSegment?
            if segmentCursor < segments.count, segments[segmentCursor].contains(time: t) {
                activeSegment = segments[segmentCursor]
            } else if segmentCursor > 0,
                      segmentCursor < segments.count,
                      (segments[segmentCursor].startTime - segments[segmentCursor - 1].endTime) <= adjacencyTolerance,
                      t >= segments[segmentCursor - 1].endTime,
                      t <= segments[segmentCursor].startTime {
                activeSegment = segments[segmentCursor]
            } else {
                activeSegment = nil
            }

            if let segment = activeSegment, segment.source == .manual {
                if !useSpringMode {
                    scaleSpring = CriticallyDampedSpring(value: currentPose.scale, velocity: 0.0)
                    centerXSpring = CriticallyDampedSpring(value: currentPose.x, velocity: 0.0)
                    centerYSpring = CriticallyDampedSpring(value: currentPose.y, velocity: 0.0)
                    activeTransition = nil
                    useSpringMode = true
                }
                let rawZoom = segment.targetZoomLevel(at: t)
                let safeZoom = rawZoom.isFinite ? max(1.0, rawZoom) : 1.0
                let targetPose = CameraPose(center: segment.focus(at: t), zoom: safeZoom)
                if step > 0 {
                    scaleSpring.step(toward: targetPose.scale, dt: dt, omega: config.zoomOmega)
                    centerXSpring.step(toward: targetPose.x, dt: dt, omega: config.panOmega)
                    centerYSpring.step(toward: targetPose.y, dt: dt, omega: config.panOmega)
                }
                currentPose = CameraPose(x: centerXSpring.value, y: centerYSpring.value, scale: scaleSpring.value)
                lastAutoTarget = currentPose
            } else if activeSegment == nil && useSpringMode {
                // Keep manual zoom-out on the spring until settled or until an auto segment begins.
                if step > 0 {
                    scaleSpring.step(toward: 1.0, dt: dt, omega: config.zoomOmega)
                    centerXSpring.step(toward: 0.5, dt: dt, omega: config.panOmega)
                    centerYSpring.step(toward: 0.5, dt: dt, omega: config.panOmega)
                }
                currentPose = CameraPose(x: centerXSpring.value, y: centerYSpring.value, scale: scaleSpring.value)
                lastAutoTarget = currentPose
            } else {
                useSpringMode = false
                let desiredTarget: CameraPose
                let cutStartTime: Double
                if let segment = activeSegment {
                    let rawZoom = segment.targetZoomLevel(at: t)
                    let safeZoom = rawZoom.isFinite ? max(1.0, rawZoom) : 1.0
                    desiredTarget = CameraPose(center: segment.focus(at: t), zoom: safeZoom)
                    if let kfIdx = segment.activeKeyframeIndex(at: t), kfIdx < segment.focusKeyframes.count {
                        cutStartTime = max(segment.startTime, segment.focusKeyframes[kfIdx].time)
                    } else {
                        cutStartTime = segment.startTime
                    }
                } else {
                    desiredTarget = .fullFrame
                    cutStartTime = segmentCursor > 0 ? segments[segmentCursor - 1].endTime : t
                }

                if !desiredTarget.isEffectivelyEqual(to: lastAutoTarget) {
                    let startT = min(t, max(0.0, cutStartTime))
                    let poseAtStart = activeTransition?.evaluate(at: startT) ?? currentPose
                    let dur = transitionDuration(
                        fromCenter: poseAtStart.center,
                        fromZoom: poseAtStart.zoom,
                        toCenter: desiredTarget.center,
                        toZoom: desiredTarget.zoom
                    )
                    activeTransition = ActiveTransition(
                        startTime: startT,
                        duration: dur,
                        from: poseAtStart,
                        to: desiredTarget
                    )
                    lastAutoTarget = desiredTarget
                }

                if let transition = activeTransition {
                    let evaluated = transition.evaluate(at: t)
                    currentPose = evaluated
                    if t >= transition.startTime + transition.duration - 1e-9 {
                        currentPose = transition.to
                        activeTransition = nil
                    }
                }
            }

            rects.append(CameraRect.clamped(centerX: currentPose.x, centerY: currentPose.y, zoom: currentPose.zoom))
        }

        return rects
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
