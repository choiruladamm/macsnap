import AppKit
import AVFoundation

/// Checks and requests microphone authorization only when the user enables microphone recording.
enum MicrophonePermission {
    static var authorizationStatus: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    static var isAuthorized: Bool {
        authorizationStatus == .authorized
    }

    static var isDeniedOrRestricted: Bool {
        let status = authorizationStatus
        return status == .denied || status == .restricted
    }

    /// Requests microphone access only if not yet determined; never re-prompts when denied.
    static func requestAccessIfNeeded() async -> Bool {
        switch authorizationStatus {
        case .authorized:
            true
        case .notDetermined:
            await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            false
        @unknown default:
            false
        }
    }

    static func openSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}
