import Foundation

/// Retime plan built from idle ranges: maps source time ↔ output time for Off / Speed up / Cut.
///
/// Both mappings are monotonic (non-decreasing). Inside a cut, every source time maps to the same
/// output instant, so `outputTime → sourceTime` returns the cut's start for that instant.
nonisolated struct RecordingPacingPlan: Codable, Equatable, Sendable {
    let mode: RecordingPacingMode
    let sourceDuration: Double
    /// Sorted, merged, clamped to `0...sourceDuration`.
    let ranges: [RecordingIdleRange]

    init(mode: RecordingPacingMode, ranges: [RecordingIdleRange], sourceDuration: Double) {
        let safeDuration = sourceDuration.isFinite ? max(0.0, sourceDuration) : 0.0
        self.mode = mode.sanitized
        self.sourceDuration = safeDuration
        self.ranges = RecordingIdleRange.normalized(ranges, within: safeDuration)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            mode: try container.decode(RecordingPacingMode.self, forKey: .mode),
            ranges: try container.decode([RecordingIdleRange].self, forKey: .ranges),
            sourceDuration: try container.decode(Double.self, forKey: .sourceDuration)
        )
    }

    /// Output seconds per source second inside a range (`1` = untouched, `0` = cut).
    private var rangeRate: Double {
        switch mode {
        case .off: 1.0
        case let .speedUp(factor): 1.0 / factor
        case .cut: 0.0
        }
    }

    var isIdentity: Bool {
        rangeRate == 1.0 || ranges.isEmpty
    }

    var outputDuration: Double {
        outputTime(forSourceTime: sourceDuration)
    }

    func outputTime(forSourceTime time: Double) -> Double {
        let t = min(max(time.isFinite ? time : 0.0, 0.0), sourceDuration)
        let rate = rangeRate
        guard rate != 1.0 else { return t }
        var removed = 0.0
        for range in ranges {
            guard range.start < t else { break }
            removed += (min(t, range.end) - range.start) * (1.0 - rate)
        }
        return t - removed
    }

    func sourceTime(forOutputTime time: Double) -> Double {
        let output = max(time.isFinite ? time : 0.0, 0.0)
        let rate = rangeRate
        guard rate != 1.0 else { return min(output, sourceDuration) }
        var sourceCursor = 0.0
        var outputCursor = 0.0
        for range in ranges {
            let gap = range.start - sourceCursor
            if output <= outputCursor + gap {
                return sourceCursor + (output - outputCursor)
            }
            outputCursor += gap
            let scaled = range.duration * rate
            if scaled > 0, output <= outputCursor + scaled {
                return range.start + (output - outputCursor) / rate
            }
            outputCursor += scaled
            sourceCursor = range.end
        }
        return min(sourceDuration, sourceCursor + (output - outputCursor))
    }

    /// True when `time` sits strictly inside a range that is cut from the output.
    func isCut(sourceTime time: Double) -> Bool {
        guard case .cut = mode else { return false }
        return ranges.contains { time > $0.start && time < $0.end }
    }

    // MARK: - Remapping

    /// Remaps zoom segments (and their focus keyframes) onto the output timeline.
    /// A segment that collapses below `minDuration` (e.g. it lay entirely inside a cut) is dropped;
    /// the monotonic mapping never inverts start/end.
    func remapped(_ segments: [ZoomSegment], minDuration: Double = 1.0 / 60.0) -> [ZoomSegment] {
        segments.compactMap { segment in
            let start = outputTime(forSourceTime: segment.startTime)
            let end = outputTime(forSourceTime: segment.endTime)
            guard end - start >= minDuration else { return nil }
            var copy = segment
            copy.startTime = start
            copy.endTime = end
            copy.focusKeyframes = segment.focusKeyframes.map { keyframe in
                var mapped = keyframe
                mapped.time = outputTime(forSourceTime: keyframe.time)
                return mapped
            }
            return copy
        }
    }

    /// Remaps recorded shortcut events onto the output timeline; events inside a cut are dropped.
    /// Feed the result to `ShortcutOverlayTimeline` to get output-timed overlay cues.
    func remapped(_ events: [RecordingEventLog.ShortcutEvent]) -> [RecordingEventLog.ShortcutEvent] {
        events.compactMap { event in
            guard event.t.isFinite, !isCut(sourceTime: event.t) else { return nil }
            return RecordingEventLog.ShortcutEvent(t: outputTime(forSourceTime: event.t), display: event.display)
        }
    }
}
