import CoreGraphics
import Foundation

/// Pure, deterministic camera trajectory computed from zoom segments and cursor samples.
///
/// Uses critically damped springs for both zoom scale and focal position (zero overshoot, smooth
/// settle), smoothly pans across intra-session `focusKeyframes` and back-to-back adjacent segments
/// without zooming out, and applies a viewport-proportional dead-zone inside active auto segments
/// so small cursor movements or idle jitter never pan the camera.
///
/// The trajectory is baked at a fixed internal rate (`sampleRateHz`, default 60 Hz) so random-access
/// evaluation `cameraRect(at:)` is $O(1)$, lock-free `Sendable`, and produces identical frames during
/// out-of-order `AVVideoCompositing` requests or F8c timeline scrubbing.
nonisolated struct ZoomCameraTimeline: Sendable {
    nonisolated struct Config: Equatable, Sendable {
        /// Critically damped spring angular frequency (rad/s) for zoom transitions.
        var zoomOmega: Double
        /// Critically damped spring angular frequency (rad/s) for camera panning.
        var panOmega: Double
        /// Dead-zone half-extent as a fraction of the zoomed viewport width/height (0.24 => middle 48% is dead-zone).
        var deadZoneHalfFraction: Double
        /// Fixed internal baking rate in Hz.
        var sampleRateHz: Double

        static let `default` = Config(
            zoomOmega: 8.5,
            panOmega: 7.5,
            deadZoneHalfFraction: 0.24,
            sampleRateHz: 60.0
        )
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
                return lhs.startTime < rhs.startTime
            }
            return lhs.endTime < rhs.endTime
        }
        let sortedCursor = cursorSamples
            .filter { $0.t.isFinite && $0.x.isFinite && $0.y.isFinite }
            .sorted { $0.t < $1.t }
        let width = Double(videoSize.width)
        let height = Double(videoSize.height)

        let totalSteps = max(1, Int(ceil(safeDuration * rate)))
        let dt = 1.0 / rate
        let adjacencyTolerance = dt + 1e-6

        var rects: [CameraRect] = []
        rects.reserveCapacity(totalSteps + 1)

        var scaleSpring = CriticallyDampedSpring(value: 1.0)
        var centerXSpring = CriticallyDampedSpring(value: 0.5)
        var centerYSpring = CriticallyDampedSpring(value: 0.5)

        var activeSegmentID: UUID?
        var activeKeyframeIndex: Int?
        var anchorX = 0.5
        var anchorY = 0.5
        var segmentCursor = 0
        var cursorIndex = 0
        var latestCursor: ZoomFocusPoint?

        for step in 0...totalSteps {
            let t = min(Double(step) * dt, safeDuration)

            // Advance cursor sample pointer to latest sample at or before `t`.
            while cursorIndex < sortedCursor.count && sortedCursor[cursorIndex].t <= t {
                let sample = sortedCursor[cursorIndex]
                if sample.inside, width.isFinite, height.isFinite, width > 0, height > 0 {
                    latestCursor = ZoomFocusPoint(
                        pixelX: sample.x,
                        pixelY: sample.y,
                        videoWidth: width,
                        videoHeight: height
                    )
                }
                cursorIndex += 1
            }

            // Advance active segment pointer.
            while segmentCursor < sortedSegments.count && sortedSegments[segmentCursor].endTime < t {
                segmentCursor += 1
            }

            let activeSegment: ZoomSegment?
            if segmentCursor < sortedSegments.count, sortedSegments[segmentCursor].contains(time: t) {
                activeSegment = sortedSegments[segmentCursor]
            } else if segmentCursor > 0,
                      segmentCursor < sortedSegments.count,
                      (sortedSegments[segmentCursor].startTime - sortedSegments[segmentCursor - 1].endTime) <= adjacencyTolerance,
                      t >= sortedSegments[segmentCursor - 1].endTime,
                      t <= sortedSegments[segmentCursor].startTime {
                // Treat back-to-back adjacent segments as a continuous pan without zooming out.
                activeSegment = sortedSegments[segmentCursor]
            } else {
                activeSegment = nil
            }

            let targetScale: Double
            let targetX: Double
            let targetY: Double

            if let segment = activeSegment {
                let kfIdx = segment.activeKeyframeIndex(at: t)
                let rawZoom = segment.targetZoomLevel(at: t)
                let safeZoom = rawZoom.isFinite ? max(1.0, rawZoom) : 1.0
                targetScale = 1.0 / safeZoom
                let halfSpan = targetScale * 0.5

                if activeSegmentID != segment.id {
                    activeSegmentID = segment.id
                    activeKeyframeIndex = kfIdx
                    let initialFocus = segment.focus(at: t).clamped(forZoomLevel: safeZoom)
                    anchorX = initialFocus.x
                    anchorY = initialFocus.y
                } else if kfIdx != activeKeyframeIndex {
                    activeKeyframeIndex = kfIdx
                    let nextFocus = segment.focus(at: t).clamped(forZoomLevel: safeZoom)
                    anchorX = nextFocus.x
                    anchorY = nextFocus.y
                } else if segment.source != .manual, let cursor = latestCursor {
                    let allowDeadZoneFollow: Bool
                    if let kfIdx, kfIdx < segment.focusKeyframes.count {
                        let kf = segment.focusKeyframes[kfIdx]
                        allowDeadZoneFollow = (kf.zoomLevel == nil) && (t >= kf.time + 0.15)
                    } else {
                        allowDeadZoneFollow = true
                    }

                    if allowDeadZoneFollow {
                        // Dead-zone follow for auto segments: only pull the anchor when the cursor exits the central dead-zone.
                        // Manual / user-repositioned segments stay locked on their chosen `segment.focus`.
                        let deadZone = targetScale * min(max(config.deadZoneHalfFraction, 0.0), 0.45)
                        let dx = cursor.x - anchorX
                        let dy = cursor.y - anchorY
                        if abs(dx) > deadZone {
                            anchorX = cursor.x - (dx > 0 ? deadZone : -deadZone)
                        }
                        if abs(dy) > deadZone {
                            anchorY = cursor.y - (dy > 0 ? deadZone : -deadZone)
                        }
                    }
                    anchorX = min(max(anchorX, halfSpan), 1.0 - halfSpan)
                    anchorY = min(max(anchorY, halfSpan), 1.0 - halfSpan)
                } else {
                    anchorX = min(max(anchorX, halfSpan), 1.0 - halfSpan)
                    anchorY = min(max(anchorY, halfSpan), 1.0 - halfSpan)
                }

                targetX = anchorX
                targetY = anchorY
            } else {
                activeSegmentID = nil
                activeKeyframeIndex = nil
                targetScale = 1.0
                targetX = 0.5
                targetY = 0.5
                anchorX = 0.5
                anchorY = 0.5
            }

            if step > 0 {
                scaleSpring.step(toward: targetScale, dt: dt, omega: config.zoomOmega)
                centerXSpring.step(toward: targetX, dt: dt, omega: config.panOmega)
                centerYSpring.step(toward: targetY, dt: dt, omega: config.panOmega)
            }

            let clampedScale = min(max(scaleSpring.value.isFinite ? scaleSpring.value : 1.0, 0.1), 1.0)
            let zoom = 1.0 / clampedScale
            let cx = centerXSpring.value.isFinite ? centerXSpring.value : 0.5
            let cy = centerYSpring.value.isFinite ? centerYSpring.value : 0.5
            rects.append(CameraRect.clamped(centerX: cx, centerY: cy, zoom: zoom))
        }

        self.bakedRects = rects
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
