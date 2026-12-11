import AVFoundation
import Foundation
import Observation

/// Manages the recording toolbar's presentation lifecycle, microphone permission/device refresh,
/// and level meter coordination across repeated open/close cycles.
@Observable
final class RecordingToolbarSessionModel {
    private(set) var isPresented = false
    private(set) var presentationCount = 0
    private(set) var microphoneAvailability: RecordingMicrophoneAvailability
    private(set) var availableMicrophones: [RecordingAudioInputDevice]
    private(set) var diskSpaceStatus: RecordingDiskSpaceStatus
    /// Mirrors the panel's key status; Esc/Return only reach the toolbar while it is key.
    var isPanelKey = false

    @ObservationIgnored private let authorizationStatusProvider: () -> AVAuthorizationStatus
    @ObservationIgnored private let devicesProvider: () -> [RecordingAudioInputDevice]
    @ObservationIgnored private let diskSpaceProvider: () -> Int64?
    @ObservationIgnored private let meterUpdater: (_ isEnabled: Bool, _ deviceID: String?, _ isAuthorized: Bool) -> Void
    @ObservationIgnored private let meterStopper: () -> Void

    init(
        authorizationStatusProvider: @escaping () -> AVAuthorizationStatus = { MicrophonePermission.authorizationStatus },
        devicesProvider: @escaping () -> [RecordingAudioInputDevice] = { RecordingAudioInputDevice.availableDevices() },
        diskSpaceProvider: @escaping () -> Int64? = { RecordingDiskSpacePolicy.availableCapacityBytes(for: SaveFolder.url) },
        meterUpdater: @escaping (_ isEnabled: Bool, _ deviceID: String?, _ isAuthorized: Bool) -> Void,
        meterStopper: @escaping () -> Void
    ) {
        self.authorizationStatusProvider = authorizationStatusProvider
        self.devicesProvider = devicesProvider
        self.diskSpaceProvider = diskSpaceProvider
        self.meterUpdater = meterUpdater
        self.meterStopper = meterStopper
        self.microphoneAvailability = RecordingMicrophoneAvailability(status: authorizationStatusProvider())
        self.availableMicrophones = devicesProvider()
        self.diskSpaceStatus = RecordingDiskSpacePolicy.evaluate(availableBytes: diskSpaceProvider())
    }

    /// Called every time the floating toolbar is presented so permission status, connected devices,
    /// and the live level meter are always fresh even when the panel is reused.
    func didPresent(isMicrophoneEnabled: Bool, selectedDeviceID: String?) {
        isPresented = true
        presentationCount += 1
        refresh(isMicrophoneEnabled: isMicrophoneEnabled, selectedDeviceID: selectedDeviceID)
    }

    func didDismiss() {
        isPresented = false
        meterStopper()
    }

    func refresh(isMicrophoneEnabled: Bool, selectedDeviceID: String?) {
        microphoneAvailability = RecordingMicrophoneAvailability(status: authorizationStatusProvider())
        availableMicrophones = devicesProvider()
        refreshDiskSpace()
        syncMeter(isMicrophoneEnabled: isMicrophoneEnabled, selectedDeviceID: selectedDeviceID)
    }

    func refreshDiskSpace() {
        diskSpaceStatus = RecordingDiskSpacePolicy.evaluate(availableBytes: diskSpaceProvider())
    }

    func syncMeter(isMicrophoneEnabled: Bool, selectedDeviceID: String?) {
        guard isPresented else {
            meterStopper()
            return
        }
        let resolvedDeviceID = RecordingAudioInputDevice.resolvedDeviceID(
            savedID: selectedDeviceID,
            availableIDs: availableMicrophones.map(\.id)
        )
        meterUpdater(isMicrophoneEnabled, resolvedDeviceID, microphoneAvailability == .available)
    }
}
