import AVFoundation
import Foundation

/// Permission state presented by the recording toolbar's microphone control.
nonisolated enum RecordingMicrophoneAvailability: Equatable, Sendable {
    case available
    case notDetermined
    case unavailable

    init(status: AVAuthorizationStatus) {
        switch status {
        case .authorized:
            self = .available
        case .notDetermined:
            self = .notDetermined
        case .denied, .restricted:
            self = .unavailable
        @unknown default:
            self = .unavailable
        }
    }
}
