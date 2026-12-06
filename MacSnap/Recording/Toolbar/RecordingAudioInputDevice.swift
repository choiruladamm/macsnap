import AVFoundation
import CoreAudio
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

    /// Resolves the concrete device ID that will capture audio: `savedID` if available, else the default input device.
    static func effectiveDeviceID(savedID: String?, devices: [RecordingAudioInputDevice]) -> String? {
        if let resolved = resolvedDeviceID(savedID: savedID, availableIDs: devices.map(\.id)) {
            return resolved
        }
        return devices.first(where: \.isDefault)?.id ?? devices.first?.id
    }

    /// Queries CoreAudio's read-only input mute property for the given device (or system default input when `nil`).
    static func isDeviceMuted(uniqueID: String?) -> Bool {
        guard let deviceID = coreAudioDeviceID(forUniqueID: uniqueID) else {
            return false
        }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else {
            return false
        }
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &muted)
        return status == noErr && muted != 0
    }

    private static func coreAudioDeviceID(forUniqueID uniqueID: String?) -> AudioDeviceID? {
        if let uniqueID, !uniqueID.isEmpty {
            var deviceID = AudioDeviceID(0)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            var cfUID: CFString = uniqueID as CFString
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let status = withUnsafeMutablePointer(to: &cfUID) { uidPointer in
                AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject),
                    &address,
                    UInt32(MemoryLayout<CFString>.size),
                    uidPointer,
                    &size,
                    &deviceID
                )
            }
            if status == noErr, deviceID != kAudioObjectUnknown {
                return deviceID
            }
        }

        var defaultDeviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &defaultDeviceID
        )
        guard status == noErr, defaultDeviceID != kAudioObjectUnknown else {
            return nil
        }
        return defaultDeviceID
    }
}
