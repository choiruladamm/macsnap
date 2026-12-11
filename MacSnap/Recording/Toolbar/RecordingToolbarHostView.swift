import AVFoundation
import SwiftUI

/// Live container binding `RecordingToolbarView` to `AppPreferences`, microphone devices,
/// and the live input level meter without prompting for microphone permission on open.
struct RecordingToolbarHostView: View {
    let meter: RecordingMicLevelMeter
    let sessionModel: RecordingToolbarSessionModel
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

    @AppStorage(AppPreferences.recordingHideNotificationsKey)
    private var hideNotifications = AppPreferences.defaultRecordingHideNotifications

    @AppStorage(AppPreferences.recordingHideDesktopIconsKey)
    private var hideDesktopIcons = AppPreferences.defaultRecordingHideDesktopIcons

    @AppStorage(AppPreferences.recordingShowKeyboardShortcutsKey)
    private var showKeyboardShortcuts = AppPreferences.defaultRecordingShowKeyboardShortcuts

    private var selectedMode: RecordingSourceMode {
        RecordingSourceMode(rawValue: modeRawValue) ?? AppPreferences.defaultRecordingToolbarMode
    }

    private var selectedDeviceID: String? {
        RecordingAudioInputDevice.resolvedDeviceID(
            savedID: microphoneDeviceID,
            availableIDs: sessionModel.availableMicrophones.map(\.id)
        )
    }

    private var countdownDuration: RecordingCountdownDuration {
        RecordingCountdownDuration(rawValue: countdownSecondsRawValue) ?? AppPreferences.defaultRecordingCountdownDuration
    }

    var body: some View {
        RecordingToolbarView(
            state: RecordingToolbarState(
                mode: selectedMode,
                isMicrophoneEnabled: recordMicrophone,
                microphoneAvailability: sessionModel.microphoneAvailability,
                microphoneLevel: meter.level,
                selectedMicrophoneDeviceID: selectedDeviceID,
                availableMicrophones: sessionModel.availableMicrophones,
                isSystemAudioEnabled: recordSystemAudio,
                countdownDuration: countdownDuration,
                zoomStyle: zoomStyle,
                showRecordingControls: showRecordingControls,
                hideNotifications: hideNotifications,
                hideDesktopIcons: hideDesktopIcons,
                showKeyboardShortcuts: showKeyboardShortcuts,
                diskSpaceStatus: sessionModel.diskSpaceStatus,
                isKeyboardFocused: sessionModel.isPanelKey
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
                onToggleHideNotifications: toggleHideNotifications,
                onToggleHideDesktopIcons: toggleHideDesktopIcons,
                onToggleShowKeyboardShortcuts: toggleShowKeyboardShortcuts,
                onRecord: startRecording,
                onClose: onClose
            )
        )
        .task {
            syncCountdownFromPreferences()
            refreshMicrophoneState()
            await observeEnvironmentChanges()
        }
        .onChange(of: sessionModel.presentationCount) { _, _ in
            syncCountdownFromPreferences()
            refreshMicrophoneState()
        }
        .onChange(of: recordMicrophone) { _, _ in
            syncMeter()
        }
        .onChange(of: microphoneDeviceID) { _, _ in
            syncMeter()
        }
        .onDisappear {
            sessionModel.didDismiss()
        }
    }

    private func selectMode(_ mode: RecordingSourceMode) {
        modeRawValue = mode.rawValue
    }

    private func toggleMicrophone() {
        guard sessionModel.microphoneAvailability != .unavailable else { return }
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

    private func toggleHideNotifications() {
        hideNotifications.toggle()
    }

    private func toggleHideDesktopIcons() {
        hideDesktopIcons.toggle()
    }

    private func toggleShowKeyboardShortcuts() {
        showKeyboardShortcuts.toggle()
    }

    private func startRecording() {
        onRecord(selectedMode)
    }

    private func syncCountdownFromPreferences() {
        AppPreferences.syncCountdownPreferenceIfNeeded()
        countdownSecondsRawValue = AppPreferences.recordingCountdownDuration.rawValue
    }

    private func refreshMicrophoneState() {
        sessionModel.refresh(
            isMicrophoneEnabled: recordMicrophone,
            selectedDeviceID: microphoneDeviceID
        )
    }

    private func syncMeter() {
        sessionModel.syncMeter(
            isMicrophoneEnabled: recordMicrophone,
            selectedDeviceID: microphoneDeviceID
        )
    }

    private func observeEnvironmentChanges() async {
        let saveFolderDidChange = SaveFolder.didChangeNotification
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
            group.addTask {
                for await _ in NotificationCenter.default.notifications(named: saveFolderDidChange) {
                    await MainActor.run { sessionModel.refreshDiskSpace() }
                }
            }
        }
    }
}
