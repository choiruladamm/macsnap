import AVFoundation
import SwiftUI

/// Live container binding `RecordingToolbarView` to `AppPreferences`, microphone devices,
/// and the live input level meter without prompting for microphone permission on open.
struct RecordingToolbarHostView: View {
    let meter: RecordingMicLevelMeter
    let onRecord: (RecordingSourceMode) -> Void
    let onClose: () -> Void

    @AppStorage(AppPreferences.recordingToolbarModeKey)
    private var modeRawValue = AppPreferences.defaultRecordingToolbarMode.rawValue

    @AppStorage(AppPreferences.recordMicrophoneKey)
    private var recordMicrophone = AppPreferences.defaultRecordMicrophone

    @AppStorage(AppPreferences.recordMicrophoneDeviceIDKey)
    private var microphoneDeviceID = ""

    @AppStorage(AppPreferences.recordSystemAudioKey)
    private var recordSystemAudio = AppPreferences.defaultRecordSystemAudio

    @AppStorage(AppPreferences.recordingCountdownSecondsKey)
    private var countdownSecondsRawValue = AppPreferences.defaultRecordingCountdownDuration.rawValue

    @AppStorage(AppPreferences.recordingZoomStyleKey)
    private var zoomStyle = AppPreferences.defaultRecordingZoomStyle

    @AppStorage(AppPreferences.recordingShowControlsKey)
    private var showRecordingControls = AppPreferences.defaultRecordingShowControls

    @State private var microphoneAvailability = RecordingMicrophoneAvailability(
        status: MicrophonePermission.authorizationStatus
    )
    @State private var availableMicrophones: [RecordingAudioInputDevice] = []

    private var selectedMode: RecordingSourceMode {
        RecordingSourceMode(rawValue: modeRawValue) ?? AppPreferences.defaultRecordingToolbarMode
    }

    private var selectedDeviceID: String? {
        let trimmed = microphoneDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private var countdownDuration: RecordingCountdownDuration {
        RecordingCountdownDuration(rawValue: countdownSecondsRawValue) ?? AppPreferences.defaultRecordingCountdownDuration
    }

    var body: some View {
        RecordingToolbarView(
            state: RecordingToolbarState(
                mode: selectedMode,
                isMicrophoneEnabled: recordMicrophone,
                microphoneAvailability: microphoneAvailability,
                microphoneLevel: meter.level,
                selectedMicrophoneDeviceID: selectedDeviceID,
                availableMicrophones: availableMicrophones,
                isSystemAudioEnabled: recordSystemAudio,
                countdownDuration: countdownDuration,
                zoomStyle: zoomStyle,
                showRecordingControls: showRecordingControls
            ),
            actions: RecordingToolbarView.Actions(
                onSelectMode: selectMode,
                onToggleMicrophone: toggleMicrophone,
                onSelectMicrophoneDevice: selectMicrophoneDevice,
                onOpenMicrophoneSettings: MicrophonePermission.openSettings,
                onToggleSystemAudio: toggleSystemAudio,
                onSelectCountdown: selectCountdown,
                onSelectZoomStyle: selectZoomStyle,
                onToggleShowRecordingControls: toggleShowRecordingControls,
                onRecord: startRecording,
                onClose: onClose
            )
        )
        .task {
            AppPreferences.syncCountdownPreferenceIfNeeded()
            countdownSecondsRawValue = AppPreferences.recordingCountdownDuration.rawValue
            refreshMicrophoneState()
            await observeEnvironmentChanges()
        }
        .onChange(of: recordMicrophone) { _, _ in
            syncMeter()
        }
        .onChange(of: microphoneDeviceID) { _, _ in
            syncMeter()
        }
        .onDisappear {
            meter.stop()
        }
    }

    private func selectMode(_ mode: RecordingSourceMode) {
        modeRawValue = mode.rawValue
    }

    private func toggleMicrophone() {
        guard microphoneAvailability != .unavailable else { return }
        recordMicrophone.toggle()
    }

    private func selectMicrophoneDevice(_ deviceID: String?) {
        microphoneDeviceID = deviceID ?? ""
        AppPreferences.setRecordMicrophoneDeviceID(deviceID)
    }

    private func toggleSystemAudio() {
        recordSystemAudio.toggle()
    }

    private func selectCountdown(_ duration: RecordingCountdownDuration) {
        countdownSecondsRawValue = duration.rawValue
        AppPreferences.setCountdownDuration(duration)
    }

    private func selectZoomStyle(_ style: ZoomStyle) {
        zoomStyle = style
    }

    private func toggleShowRecordingControls() {
        showRecordingControls.toggle()
    }

    private func startRecording() {
        onRecord(selectedMode)
    }

    private func refreshMicrophoneState() {
        microphoneAvailability = RecordingMicrophoneAvailability(status: MicrophonePermission.authorizationStatus)
        availableMicrophones = RecordingAudioInputDevice.availableDevices()
        syncMeter()
    }

    private func syncMeter() {
        meter.update(
            isEnabled: recordMicrophone,
            deviceID: selectedDeviceID,
            isAuthorized: microphoneAvailability == .available
        )
    }

    private func observeEnvironmentChanges() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
                    await MainActor.run { refreshMicrophoneState() }
                }
            }
            group.addTask {
                for await _ in NotificationCenter.default.notifications(named: AVCaptureDevice.wasConnectedNotification) {
                    await MainActor.run { refreshMicrophoneState() }
                }
            }
            group.addTask {
                for await _ in NotificationCenter.default.notifications(named: AVCaptureDevice.wasDisconnectedNotification) {
                    await MainActor.run { refreshMicrophoneState() }
                }
            }
        }
    }
}
