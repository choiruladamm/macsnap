import CoreGraphics
import Foundation

/// Pure, deterministic cursor trajectory evaluator supporting smoothed movement, idle hiding,
/// click press bounce, and click ripple timing.
nonisolated struct CursorTimeline: Sendable {
    private struct BakedSample: Sendable {
        let x: Double
        let y: Double
        let opacity: Double
        let pressScale: Double
    }

    private struct ClickRecord: Sendable {
        let time: Double
        let position: ZoomFocusPoint
        let button: RecordingEventLog.MouseButton
    }

    static let rippleDurationSeconds = 0.42
    private static let sampleRateHz = 60.0
    private static let smoothingOmega = 26.0
    private static let idleMovementThreshold = 0.0025
    private static let fadeOutDuration = 0.25
    private static let fadeInDuration = 0.12

    let duration: Double
    private let bakedSamples: [BakedSample]
    private let clicks: [ClickRecord]
    private let showClickHighlight: Bool

    init(
        duration: Double,
        videoSize: CGSize,
        cursorSamples: [RecordingEventLog.CursorSample],
        events: [RecordingEventLog.InputEvent],
        style: RecordingCursorStyle = .default
    ) {
        let safeDuration = max(0.0, duration)
        let width = Double(videoSize.width)
        let height = Double(videoSize.height)
        self.duration = safeDuration
        self.showClickHighlight = style.showClickHighlight

        guard width > 0, height > 0, safeDuration > 0 else {
            self.bakedSamples = []
            self.clicks = []
            return
        }

        let sortedSamples = cursorSamples.sorted { $0.t < $1.t }
        let sortedEvents = events.sorted { $0.timestamp < $1.timestamp }

        // Collect click records and button-press spans / activity timestamps.
        var clickRecords: [ClickRecord] = []
        var activityTimes: [Double] = []
        var buttonTransitions: [(t: Double, pressed: Bool)] = []

        for event in sortedEvents {
            switch event {
            case let .mouseDown(t, x, y, button, _, inside):
                guard inside else { continue }
                let pos = ZoomFocusPoint(pixelX: x, pixelY: y, videoWidth: width, videoHeight: height)
                clickRecords.append(ClickRecord(time: t, position: pos, button: button))
                activityTimes.append(t)
                buttonTransitions.append((t: t, pressed: true))
            case let .mouseUp(t, _, _, _, _):
                buttonTransitions.append((t: t, pressed: false))
                activityTimes.append(t)
            case let .scroll(t, _, _, _, _, _, inside):
                if inside {
                    activityTimes.append(t)
                }
            case .keyDown:
                break
            }
        }

        self.clicks = clickRecords

        // If no cursor samples AND no clicks exist, cursor stays hidden.
        guard !sortedSamples.isEmpty || !clickRecords.isEmpty else {
            self.bakedSamples = []
            return
        }

        let totalSteps = max(1, Int(ceil(safeDuration * Self.sampleRateHz)))
        let dt = 1.0 / Self.sampleRateHz

        var baked: [BakedSample] = []
        baked.reserveCapacity(totalSteps + 1)

        // Determine initial position from earliest inside sample or click.
        let initialPosition: ZoomFocusPoint
        if let firstSample = sortedSamples.first(where: { $0.inside }) {
            initialPosition = ZoomFocusPoint(
                pixelX: firstSample.x,
                pixelY: firstSample.y,
                videoWidth: width,
                videoHeight: height
            )
        } else if let firstClick = clickRecords.first {
            initialPosition = firstClick.position
        } else {
            initialPosition = .center
        }

        var springX = CriticallyDampedSpring(value: initialPosition.x)
        var springY = CriticallyDampedSpring(value: initialPosition.y)
        var pressSpring = CriticallyDampedSpring(value: 1.0)
        var currentOpacity = sortedSamples.first?.inside == false ? 0.0 : 1.0

        var sampleCursor = 0
        var activityCursor = 0
        var buttonCursor = 0
        var isPressed = false

        var lastRawPosition = initialPosition
        var lastActiveTime = 0.0
        var isCurrentlyInside = sortedSamples.isEmpty ? !clickRecords.isEmpty : sortedSamples[0].inside

        for step in 0...totalSteps {
            let t = min(Double(step) * dt, safeDuration)

            // Sample raw position via linear interpolation between adjacent cursor samples.
            while sampleCursor + 1 < sortedSamples.count && sortedSamples[sampleCursor + 1].t <= t {
                sampleCursor += 1
            }

            let rawPos: ZoomFocusPoint
            if sortedSamples.isEmpty {
                rawPos = initialPosition
            } else if sampleCursor + 1 < sortedSamples.count {
                let s0 = sortedSamples[sampleCursor]
                let s1 = sortedSamples[sampleCursor + 1]
                let span = s1.t - s0.t
                let frac = span > 1e-6 ? min(max((t - s0.t) / span, 0.0), 1.0) : 0.0
                let px = s0.x + (s1.x - s0.x) * frac
                let py = s0.y + (s1.y - s0.y) * frac
                rawPos = ZoomFocusPoint(pixelX: px, pixelY: py, videoWidth: width, videoHeight: height)
                isCurrentlyInside = frac < 0.5 ? s0.inside : s1.inside
            } else {
                let last = sortedSamples[sampleCursor]
                rawPos = ZoomFocusPoint(pixelX: last.x, pixelY: last.y, videoWidth: width, videoHeight: height)
                isCurrentlyInside = last.inside
            }

            // Advance click/scroll activity markers.
            var hadDiscreteActivity = false
            while activityCursor < activityTimes.count && activityTimes[activityCursor] <= t {
                lastActiveTime = max(lastActiveTime, activityTimes[activityCursor])
                hadDiscreteActivity = true
                activityCursor += 1
            }

            // Advance button pressed state.
            while buttonCursor < buttonTransitions.count && buttonTransitions[buttonCursor].t <= t {
                isPressed = buttonTransitions[buttonCursor].pressed
                buttonCursor += 1
            }

            if rawPos.distance(to: lastRawPosition) >= Self.idleMovementThreshold || hadDiscreteActivity {
                lastActiveTime = max(lastActiveTime, t)
                lastRawPosition = rawPos
            }

            if step > 0 {
                if style.smoothingEnabled {
                    springX.step(toward: rawPos.x, dt: dt, omega: Self.smoothingOmega)
                    springY.step(toward: rawPos.y, dt: dt, omega: Self.smoothingOmega)
                } else {
                    springX = CriticallyDampedSpring(value: rawPos.x)
                    springY = CriticallyDampedSpring(value: rawPos.y)
                }

                let targetPress = isPressed ? 0.86 : 1.0
                pressSpring.step(toward: targetPress, dt: dt, omega: 28.0)

                let idleSeconds = max(0.0, t - lastActiveTime)
                let shouldBeVisible = isCurrentlyInside && (!style.hideWhenIdle || idleSeconds < style.idleHideDelaySeconds)
                if shouldBeVisible {
                    currentOpacity = min(1.0, currentOpacity + dt / Self.fadeInDuration)
                } else {
                    currentOpacity = max(0.0, currentOpacity - dt / Self.fadeOutDuration)
                }
            }

            baked.append(
                BakedSample(
                    x: min(max(springX.value, 0.0), 1.0),
                    y: min(max(springY.value, 0.0), 1.0),
                    opacity: currentOpacity,
                    pressScale: min(max(pressSpring.value, 0.8), 1.05)
                )
            )
        }

        self.bakedSamples = baked
    }

    /// Evaluates cursor position, opacity, press scale, and active click ripples at `time`.
    func state(at time: Double) -> CursorFrameState {
        guard !bakedSamples.isEmpty else { return .hidden }

        let clampedTime = min(max(time, 0.0), duration)
        let exactIndex = clampedTime * Self.sampleRateHz
        let lowerIndex = min(max(Int(floor(exactIndex)), 0), bakedSamples.count - 1)
        let upperIndex = min(lowerIndex + 1, bakedSamples.count - 1)

        let pos: ZoomFocusPoint
        let opacity: Double
        let pressScale: Double
        if lowerIndex == upperIndex {
            let s = bakedSamples[lowerIndex]
            pos = ZoomFocusPoint(x: s.x, y: s.y)
            opacity = s.opacity
            pressScale = s.pressScale
        } else {
            let frac = exactIndex - Double(lowerIndex)
            let a = bakedSamples[lowerIndex]
            let b = bakedSamples[upperIndex]
            pos = ZoomFocusPoint(
                x: a.x + (b.x - a.x) * frac,
                y: a.y + (b.y - a.y) * frac
            )
            opacity = a.opacity + (b.opacity - a.opacity) * frac
            pressScale = a.pressScale + (b.pressScale - a.pressScale) * frac
        }

        var ripples: [CursorFrameState.Ripple] = []
        if showClickHighlight && !clicks.isEmpty {
            let minTime = clampedTime - Self.rippleDurationSeconds
            // Binary search for the first click >= minTime.
            var low = 0
            var high = clicks.count
            while low < high {
                let mid = (low + high) / 2
                if clicks[mid].time < minTime {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            var idx = low
            while idx < clicks.count && clicks[idx].time <= clampedTime {
                let click = clicks[idx]
                let elapsed = clampedTime - click.time
                if elapsed >= 0, elapsed <= Self.rippleDurationSeconds {
                    ripples.append(
                        CursorFrameState.Ripple(
                            position: click.position,
                            progress: elapsed / Self.rippleDurationSeconds,
                            button: click.button
                        )
                    )
                }
                idx += 1
            }
        }

        return CursorFrameState(
            position: pos,
            opacity: opacity,
            pressScale: pressScale,
            ripples: ripples
        )
    }
}
