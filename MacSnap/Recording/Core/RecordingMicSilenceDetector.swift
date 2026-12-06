import Foundation

/// Pure detector that flags a microphone as silent once its normalized input level stays below
/// `threshold` for at least `requiredDuration` continuous seconds.
nonisolated struct RecordingMicSilenceDetector: Equatable, Sendable {
    static let defaultSilenceThreshold = 0.02
    static let defaultSilenceDuration = 5.0

    let threshold: Double
    let requiredDuration: Double

    private(set) var silenceStartedAt: Double?
    private(set) var isSilent = false

    init(
        threshold: Double = RecordingMicSilenceDetector.defaultSilenceThreshold,
        requiredDuration: Double = RecordingMicSilenceDetector.defaultSilenceDuration
    ) {
        self.threshold = max(0.0, threshold)
        self.requiredDuration = max(0.0, requiredDuration)
    }

    /// Feeds one normalized level sample (`0...1`) observed at monotonic timestamp `timestamp` (seconds).
    /// Returns whether the detector is currently in the silent-warning state.
    @discardableResult
    mutating func ingest(level: Double, at timestamp: Double) -> Bool {
        guard timestamp.isFinite else { return isSilent }

        let belowThreshold = !level.isFinite || level < threshold
        if belowThreshold {
            if let startedAt = silenceStartedAt {
                if timestamp < startedAt {
                    silenceStartedAt = timestamp
                } else if timestamp - startedAt >= requiredDuration {
                    isSilent = true
                }
            } else {
                silenceStartedAt = timestamp
                if requiredDuration == 0 {
                    isSilent = true
                }
            }
        } else {
            silenceStartedAt = nil
            isSilent = false
        }
        return isSilent
    }

    mutating func reset() {
        silenceStartedAt = nil
        isSilent = false
    }
}
