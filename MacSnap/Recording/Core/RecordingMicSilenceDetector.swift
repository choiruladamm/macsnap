import Foundation

/// Pure detector that flags a microphone as silent once its normalized input level stays below
/// `threshold` for at least `requiredDuration` continuous seconds, and clears the warning only
/// after the level stays at or above `threshold` for `recoveryDuration` continuous seconds (hysteresis).
nonisolated struct RecordingMicSilenceDetector: Equatable, Sendable {
    static let defaultSilenceThreshold = 0.02
    static let defaultSilenceDuration = 5.0
    static let defaultRecoveryDuration = 1.0

    let threshold: Double
    let requiredDuration: Double
    let recoveryDuration: Double

    private(set) var silenceStartedAt: Double?
    private(set) var recoveryStartedAt: Double?
    private(set) var isSilent = false

    init(
        threshold: Double = RecordingMicSilenceDetector.defaultSilenceThreshold,
        requiredDuration: Double = RecordingMicSilenceDetector.defaultSilenceDuration,
        recoveryDuration: Double = RecordingMicSilenceDetector.defaultRecoveryDuration
    ) {
        self.threshold = max(0.0, threshold)
        self.requiredDuration = max(0.0, requiredDuration)
        self.recoveryDuration = max(0.0, recoveryDuration)
    }

    /// Feeds one normalized level sample (`0...1`) observed at monotonic timestamp `timestamp` (seconds).
    /// Returns whether the detector is currently in the silent-warning state.
    @discardableResult
    mutating func ingest(level: Double, at timestamp: Double) -> Bool {
        guard timestamp.isFinite else { return isSilent }

        let belowThreshold = !level.isFinite || level < threshold
        if belowThreshold {
            recoveryStartedAt = nil
            if !isSilent {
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
            }
        } else if isSilent {
            if let startedAt = recoveryStartedAt {
                if timestamp < startedAt {
                    recoveryStartedAt = timestamp
                } else if timestamp - startedAt >= recoveryDuration {
                    isSilent = false
                    silenceStartedAt = nil
                    recoveryStartedAt = nil
                }
            } else {
                recoveryStartedAt = timestamp
                if recoveryDuration == 0 {
                    isSilent = false
                    silenceStartedAt = nil
                    recoveryStartedAt = nil
                }
            }
        } else {
            silenceStartedAt = nil
            recoveryStartedAt = nil
        }
        return isSilent
    }

    mutating func reset() {
        silenceStartedAt = nil
        recoveryStartedAt = nil
        isSilent = false
    }
}
