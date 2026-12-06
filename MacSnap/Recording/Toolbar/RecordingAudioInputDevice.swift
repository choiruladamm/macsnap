import AVFoundation
import Foundation

/// An audio input device available for microphone capture.
nonisolated struct RecordingAudioInputDevice: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let name: String
    let isDefault: Bool

    /// Discovers connected audio input devices without triggering a microphone permission prompt.
    static func availableDevices() -> [RecordingAudioInputDevice] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        let defaultID = AVCaptureDevice.default(for: .audio)?.uniqueID
        return discovery.devices
            .map { device in
                RecordingAudioInputDevice(
                    id: device.uniqueID,
                    name: device.localizedName,
                    isDefault: device.uniqueID == defaultID
                )
            }
            .sorted { lhs, rhs in
                if lhs.isDefault != rhs.isDefault {
                    return lhs.isDefault
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    /// Returns `savedID` if it matches a currently available device; otherwise `nil` (use system default).
    static func resolvedDeviceID(savedID: String?, availableIDs: [String]) -> String? {
        let trimmed = savedID?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty, availableIDs.contains(trimmed) else {
            return nil
        }
        return trimmed
    }

    /// Checks live audio input devices so a stale/unplugged saved ID falls back to the system default.
    static func resolvedCaptureDeviceID(for savedID: String?) -> String? {
        resolvedDeviceID(savedID: savedID, availableIDs: availableDevices().map(\.id))
    }
}
