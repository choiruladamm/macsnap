import Foundation

/// A half-open stretch `[start, end)` in seconds on the source video timeline.
/// Used for detected idle ranges, mic/speech activity input and pacing plan ranges.
nonisolated struct RecordingIdleRange: Codable, Equatable, Hashable, Sendable {
    let start: Double
    let end: Double

    init(start: Double, end: Double) {
        let safeStart = start.isFinite ? start : 0.0
        self.start = safeStart
        self.end = end.isFinite ? max(safeStart, end) : safeStart
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            start: try container.decode(Double.self, forKey: .start),
            end: try container.decode(Double.self, forKey: .end)
        )
    }

    var duration: Double {
        end - start
    }

    func overlaps(_ other: RecordingIdleRange) -> Bool {
        start < other.end && other.start < end
    }

    /// Sorts, clamps to `0...duration`, drops empty ranges and merges overlapping or touching ones.
    static func normalized(_ ranges: [RecordingIdleRange], within duration: Double) -> [RecordingIdleRange] {
        let limit = duration.isFinite ? max(0.0, duration) : 0.0
        let clamped = ranges
            .map { RecordingIdleRange(start: min(max($0.start, 0.0), limit), end: min(max($0.end, 0.0), limit)) }
            .filter { $0.duration > 0 }
            .sorted { $0.start < $1.start }
        var merged: [RecordingIdleRange] = []
        merged.reserveCapacity(clamped.count)
        for range in clamped {
            if let last = merged.last, range.start <= last.end {
                merged[merged.count - 1] = RecordingIdleRange(start: last.start, end: max(last.end, range.end))
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}
