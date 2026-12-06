import Foundation

/// Pure state machine combining 5-second microphone silence detection with live disconnect/mute events
/// so the HUD can display "No microphone input" while recording continues uninterrupted.
nonisolated struct RecordingMicWarningState: Equatable, Sendable {
    private(set) var isMonitoring = false
    private(set) var isPaused = false
    private(set) var activeDeviceID: String?
    private(set) var isDisconnected = false
    private(set) var isMuted = false
    private(set) var silenceDetector: RecordingMicSilenceDetector

    init(
        silenceThreshold: Double = RecordingMicSilenceDetector.defaultSilenceThreshold,
        silenceDuration: Double = RecordingMicSilenceDetector.defaultSilenceDuration,
        recoveryDuration: Double = RecordingMicSilenceDetector.defaultRecoveryDuration
    ) {
        self.silenceDetector = RecordingMicSilenceDetector(
            threshold: silenceThreshold,
            requiredDuration: silenceDuration,
            recoveryDuration: recoveryDuration
        )
    }

    var isWarningActive: Bool {
        isMonitoring && (isDisconnected || isMuted || silenceDetector.isSilent)
    }

    mutating func start(activeDeviceID: String?) {
        isMonitoring = true
        isPaused = false
        self.activeDeviceID = activeDeviceID
        isDisconnected = false
        isMuted = false
        silenceDetector.reset()
    }

    mutating func pause() {
        guard isMonitoring else { return }
        isPaused = true
        silenceDetector.reset()
    }

    mutating func resume() {
        guard isMonitoring else { return }
        isPaused = false
        silenceDetector.reset()
    }

    mutating func stop() {
        isMonitoring = false
        isPaused = false
        activeDeviceID = nil
        isDisconnected = false
        isMuted = false
        silenceDetector.reset()
    }

    mutating func ingestLevel(_ level: Double, at timestamp: Double) {
        guard isMonitoring, !isPaused else { return }
        silenceDetector.ingest(level: level, at: timestamp)
    }

    mutating func handleMuteChanged(isMuted: Bool) {
        guard isMonitoring else { return }
        self.isMuted = isMuted
    }

    /// Updates disconnect state when audio input devices connect or disconnect mid-recording.
    mutating func handleDeviceListChanged(
        availableDeviceIDs: [String],
        disconnectedDeviceID: String? = nil
    ) {
        guard isMonitoring else { return }

        if availableDeviceIDs.isEmpty {
            isDisconnected = true
            return
        }

        if let activeDeviceID {
            let activeMatchesDisconnected = disconnectedDeviceID == activeDeviceID
            let activeMissing = !availableDeviceIDs.contains(activeDeviceID)
            if activeMatchesDisconnected || activeMissing {
                isDisconnected = true
            } else if disconnectedDeviceID == nil {
                isDisconnected = false
            }
        } else if disconnectedDeviceID != nil {
            // Active system default device was unplugged mid-recording.
            isDisconnected = true
        }
    }

    /// Clears transient device warnings after the user picks another microphone mid-recording.
    mutating func selectDevice(_ deviceID: String?) {
        guard isMonitoring else { return }
        activeDeviceID = deviceID
        isDisconnected = false
        isMuted = false
        silenceDetector.reset()
    }
}
