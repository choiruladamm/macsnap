import Foundation

/// Non-destructive start and end trim range (in seconds on the master recording timeline).
nonisolated struct RecordingTrimRange: Codable, Equatable, Sendable {
    static let minDurationSeconds = 0.25

    var startTime: Double
    var endTime: Double

    init(startTime: Double, endTime: Double) {
        let safeStart = max(0.0, startTime.isFinite ? startTime : 0.0)
        let safeEnd = max(safeStart, endTime.isFinite ? endTime : safeStart)
        self.startTime = safeStart
        self.endTime = safeEnd
    }

    static func full(duration: Double) -> RecordingTrimRange {
        RecordingTrimRange(startTime: 0.0, endTime: max(0.0, duration))
    }

    var duration: Double {
        max(0.0, endTime - startTime)
    }

    /// Returns `true` when either trim handle trims away a meaningful portion of `totalDuration`.
    func isTrimmed(totalDuration: Double, tolerance: Double = 0.02) -> Bool {
        let safeDuration = max(0.0, totalDuration)
        guard safeDuration > tolerance else { return false }
        return startTime > tolerance || (safeDuration - endTime) > tolerance
    }

    /// Clamps start/end inside `0...totalDuration` while preserving at least `minDuration`.
    func clamped(
        to totalDuration: Double,
        minDuration: Double = minDurationSeconds
    ) -> RecordingTrimRange {
        let safeDuration = max(0.0, totalDuration.isFinite ? totalDuration : 0.0)
        guard safeDuration > 0 else {
            return RecordingTrimRange(startTime: 0.0, endTime: 0.0)
        }
        let effectiveMin = min(max(0.0, minDuration), safeDuration)
        var clampedStart = min(max(startTime, 0.0), safeDuration - effectiveMin)
        var clampedEnd = min(max(endTime, clampedStart + effectiveMin), safeDuration)
        if clampedEnd - clampedStart < effectiveMin {
            clampedStart = max(0.0, clampedEnd - effectiveMin)
            clampedEnd = min(safeDuration, clampedStart + effectiveMin)
        }
        return RecordingTrimRange(startTime: clampedStart, endTime: clampedEnd)
    }

    func movingStart(
        to newStart: Double,
        totalDuration: Double,
        minDuration: Double = minDurationSeconds
    ) -> RecordingTrimRange {
        let current = clamped(to: totalDuration, minDuration: minDuration)
        let effectiveMin = min(max(0.0, minDuration), max(0.0, totalDuration))
        let maxStart = max(0.0, current.endTime - effectiveMin)
        let resolvedStart = min(max(newStart.isFinite ? newStart : 0.0, 0.0), maxStart)
        return RecordingTrimRange(startTime: resolvedStart, endTime: current.endTime)
    }

    func movingEnd(
        to newEnd: Double,
        totalDuration: Double,
        minDuration: Double = minDurationSeconds
    ) -> RecordingTrimRange {
        let current = clamped(to: totalDuration, minDuration: minDuration)
        let safeDuration = max(0.0, totalDuration.isFinite ? totalDuration : 0.0)
        let effectiveMin = min(max(0.0, minDuration), safeDuration)
        let minEnd = min(safeDuration, current.startTime + effectiveMin)
        let resolvedEnd = min(max(newEnd.isFinite ? newEnd : safeDuration, minEnd), safeDuration)
        return RecordingTrimRange(startTime: current.startTime, endTime: resolvedEnd)
    }

    func contains(_ time: Double, tolerance: Double = 0.001) -> Bool {
        time >= (startTime - tolerance) && time <= (endTime + tolerance)
    }

    func clampPlayhead(_ time: Double) -> Double {
        min(max(time, startTime), endTime)
    }
}
