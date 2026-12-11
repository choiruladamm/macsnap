import Foundation

/// Pure, deterministic detector of idle stretches in a recording's event log: no cursor movement
/// beyond a small jitter threshold, no click, scroll or key event for at least `minIdleDuration`.
///
/// Every discrete input event (click, scroll, key, recorded shortcut) is padded by `safetyMargin`
/// on both sides, so no returned range contains or touches one. Ranges overlapping any supplied
/// mic/speech activity range are dropped whole.
///
/// When the log has no key timing (`keyTimingEnabled == false`, i.e. Input Monitoring not granted),
/// typing is invisible. With `assumesTypingAfterClickWithoutKeyTiming` on (default), the stillness
/// after each mouse-down until the cursor moves again is treated as possible typing and never
/// reported as idle. This is conservative: a loading wait right after a click is also kept.
nonisolated struct RecordingIdleDetector: Equatable, Sendable {
    static let defaultMinIdleDuration = 2.0
    static let defaultSafetyMargin = 0.3
    /// Video pixels (Retina 2x ≈ 2 pt).
    static let defaultMovementThreshold = 4.0

    let minIdleDuration: Double
    let safetyMargin: Double
    let movementThreshold: Double
    let assumesTypingAfterClickWithoutKeyTiming: Bool

    init(
        minIdleDuration: Double = RecordingIdleDetector.defaultMinIdleDuration,
        safetyMargin: Double = RecordingIdleDetector.defaultSafetyMargin,
        movementThreshold: Double = RecordingIdleDetector.defaultMovementThreshold,
        assumesTypingAfterClickWithoutKeyTiming: Bool = true
    ) {
        self.minIdleDuration = minIdleDuration.isFinite ? max(0.0, minIdleDuration) : Self.defaultMinIdleDuration
        self.safetyMargin = safetyMargin.isFinite ? max(0.0, safetyMargin) : Self.defaultSafetyMargin
        self.movementThreshold = movementThreshold.isFinite ? max(0.0, movementThreshold) : Self.defaultMovementThreshold
        self.assumesTypingAfterClickWithoutKeyTiming = assumesTypingAfterClickWithoutKeyTiming
    }

    func detect(
        in log: RecordingEventLog,
        micActivity: [RecordingIdleRange] = []
    ) -> [RecordingIdleRange] {
        let duration = log.video.duration.isFinite ? max(0.0, log.video.duration) : 0.0
        guard duration > 0 else { return [] }

        let movement = movementRanges(in: log.cursorSamples)
        var busy = movement

        var eventTimes = log.events.map(\.timestamp)
        eventTimes += (log.shortcutEvents ?? []).map(\.t)
        for t in eventTimes where t.isFinite {
            busy.append(RecordingIdleRange(start: t - safetyMargin, end: t + safetyMargin))
        }

        if assumesTypingAfterClickWithoutKeyTiming, !log.keyTimingEnabled {
            for event in log.events {
                guard case let .mouseDown(t, _, _, _, _, _) = event, t.isFinite else { continue }
                let resume = movement.first { $0.end > t }?.start ?? duration
                busy.append(RecordingIdleRange(start: t, end: max(t, resume)))
            }
        }

        let mergedBusy = RecordingIdleRange.normalized(busy, within: duration)
        let speech = RecordingIdleRange.normalized(micActivity, within: duration)

        var idle: [RecordingIdleRange] = []
        var cursor = 0.0
        for range in mergedBusy + [RecordingIdleRange(start: duration, end: duration)] {
            let gap = RecordingIdleRange(start: cursor, end: range.start)
            if gap.duration >= minIdleDuration, !speech.contains(where: { $0.overlaps(gap) }) {
                idle.append(gap)
            }
            cursor = max(cursor, range.end)
        }
        return idle
    }

    /// Spans between consecutive cursor samples where the pointer left a `movementThreshold` radius
    /// around the last anchor (anchor-based, so slow drift still counts and sensor jitter does not).
    private func movementRanges(in samples: [RecordingEventLog.CursorSample]) -> [RecordingIdleRange] {
        let ordered = samples.filter { $0.t.isFinite && $0.x.isFinite && $0.y.isFinite }.sorted { $0.t < $1.t }
        guard var anchor = ordered.first else { return [] }
        var ranges: [RecordingIdleRange] = []
        var previousTime = anchor.t
        for sample in ordered.dropFirst() {
            if hypot(sample.x - anchor.x, sample.y - anchor.y) > movementThreshold {
                if let last = ranges.last, previousTime <= last.end {
                    ranges[ranges.count - 1] = RecordingIdleRange(start: last.start, end: sample.t)
                } else {
                    ranges.append(RecordingIdleRange(start: previousTime, end: sample.t))
                }
                anchor = sample
            }
            previousTime = sample.t
        }
        return ranges
    }
}
