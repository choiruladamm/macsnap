import AVFoundation
import SwiftUI

/// Recording settings tab covering Audio, Capture options, and Cursor & Event logging preferences.
struct RecordingSettingsView: View {
    @AppStorage(AppPreferences.recordSystemAudioKey)
    private var recordSystemAudio = AppPreferences.defaultRecordSystemAudio

    @AppStorage(AppPreferences.recordMicrophoneKey)
    private var recordMicrophone = AppPreferences.defaultRecordMicrophone

    @AppStorage(AppPreferences.recordingCountdownKey)
    private var countdownEnabled = AppPreferences.defaultRecordingCountdown

    @AppStorage(AppPreferences.recordingFrameRateKey)
    private var frameRateRawValue = AppPreferences.defaultRecordingFrameRate.rawValue

    @AppStorage(AppPreferences.recordingCursorHighlightPlaceholderKey)
    private var cursorHighlightPlaceholder = AppPreferences.defaultRecordingCursorHighlightPlaceholder

    @State private var microphoneStatus = MicrophonePermission.authorizationStatus
    @State private var hasInputMonitoring = InputMonitoringPermission.isGranted

    var body: some View {
        Form {
            Section("Audio") {
                Toggle(isOn: $recordSystemAudio) {
                    Text("System audio")
                    Text("Record sound playing on your Mac")
                }

                Toggle(isOn: $recordMicrophone) {
                    Text("Microphone")
                    Text("Mix your voice into the recording")
                }
                .onChange(of: recordMicrophone) { _, isEnabled in
                    if isEnabled {
                        requestMicrophonePermission()
                    }
                }

                if recordMicrophone && (microphoneStatus == .denied || microphoneStatus == .restricted) {
                    LabeledContent {
                        Button("Open Microphone Settings…", action: MicrophonePermission.openSettings)
                    } label: {
                        Label("Microphone access is off", systemImage: "mic.slash")
                        Text("Recordings will continue without microphone audio until access is granted.")
                    }
                }
            }

            Section("Capture") {
                Picker("Frame rate", selection: $frameRateRawValue) {
                    ForEach(RecordingFrameRate.allCases) { rate in
                        Text(rate.title).tag(rate.rawValue)
                    }
                }
                .pickerStyle(.segmented)

                Toggle(isOn: $countdownEnabled) {
                    Text("3-second countdown")
                    Text("Show 3-2-1 before recording starts")
                }
            }

            Section("Cursor & Events") {
                Toggle(isOn: $cursorHighlightPlaceholder) {
                    Text("Show cursor highlight")
                    Text("Coming soon with auto-zoom export")
                }
                .disabled(true)

                LabeledContent {
                    if hasInputMonitoring {
                        Label("Enabled", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Open Input Monitoring…", action: InputMonitoringPermission.openSettings)
                    }
                } label: {
                    Text("Typing timing (optional)")
                    Text("Logs key-down timestamps only — typed characters are never recorded.")
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: SettingsLayout.windowWidth)
        .fixedSize(horizontal: false, vertical: true)
        .task {
            refreshPermissions()
            await observeAppActivation()
        }
    }

    private func requestMicrophonePermission() {
        Task {
            _ = await MicrophonePermission.requestAccessIfNeeded()
            microphoneStatus = MicrophonePermission.authorizationStatus
        }
    }

    private func refreshPermissions() {
        microphoneStatus = MicrophonePermission.authorizationStatus
        hasInputMonitoring = InputMonitoringPermission.isGranted
    }

    private func observeAppActivation() async {
        for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
            refreshPermissions()
        }
    }
}
