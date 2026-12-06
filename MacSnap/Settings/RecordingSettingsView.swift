import AVFoundation
import SwiftUI

/// Recording settings tab covering Audio, Capture, Auto-Zoom & Export, and Cursor & Events preferences.
struct RecordingSettingsView: View {
    @AppStorage(AppPreferences.recordSystemAudioKey)
    private var recordSystemAudio = AppPreferences.defaultRecordSystemAudio

    @AppStorage(AppPreferences.recordMicrophoneKey)
    private var recordMicrophone = AppPreferences.defaultRecordMicrophone

    @AppStorage(AppPreferences.recordingCountdownSecondsKey)
    private var countdownSecondsRawValue = AppPreferences.defaultRecordingCountdownDuration.rawValue

    @AppStorage(AppPreferences.recordingShowControlsKey)
    private var showRecordingControls = AppPreferences.defaultRecordingShowControls

    @AppStorage(AppPreferences.recordingHideNotificationsKey)
    private var hideNotifications = AppPreferences.defaultRecordingHideNotifications

    @AppStorage(AppPreferences.recordingHideDesktopIconsKey)
    private var hideDesktopIcons = AppPreferences.defaultRecordingHideDesktopIcons

    @AppStorage(AppPreferences.recordingFrameRateKey)
    private var frameRateRawValue = AppPreferences.defaultRecordingFrameRate.rawValue

    @AppStorage(AppPreferences.recordingZoomLevelKey)
    private var zoomLevel = AppPreferences.defaultRecordingZoomLevel

    @AppStorage(AppPreferences.recordingZoomStyleKey)
    private var zoomStyle = AppPreferences.defaultRecordingZoomStyle

    @AppStorage(AppPreferences.recordingZoomSensitivityKey)
    private var zoomSensitivityRawValue = AppPreferences.defaultRecordingZoomSensitivity.rawValue

    @AppStorage(AppPreferences.recordingAutoExportKey)
    private var autoExportOnStop = AppPreferences.defaultRecordingAutoExport

    @AppStorage(AppPreferences.recordingExportCodecKey)
    private var exportCodecRawValue = AppPreferences.defaultRecordingExportCodec.rawValue

    @AppStorage(AppPreferences.recordingExportResolutionKey)
    private var exportResolutionRawValue = AppPreferences.defaultRecordingExportResolution.rawValue

    @AppStorage(AppPreferences.recordingFrameStyleEnabledKey)
    private var frameStyleEnabled = AppPreferences.defaultRecordingFrameStyleEnabled

    @AppStorage(AppPreferences.recordingCursorSizeKey)
    private var cursorSizeRawValue = AppPreferences.defaultRecordingCursorSize.rawValue

    @AppStorage(AppPreferences.recordingClickHighlightKey)
    private var clickHighlight = AppPreferences.defaultRecordingClickHighlight

    @AppStorage(AppPreferences.recordingHideIdleCursorKey)
    private var hideIdleCursor = AppPreferences.defaultRecordingHideIdleCursor

    @State private var microphoneStatus = MicrophonePermission.authorizationStatus
    @State private var hasInputMonitoring = InputMonitoringPermission.isGranted
    @AppStorage("recordingInputMonitoringRequested") private var requestedInputMonitoring = false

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

                Picker("Countdown", selection: $countdownSecondsRawValue) {
                    ForEach(RecordingCountdownDuration.allCases) { duration in
                        Text(duration.shortTitle).tag(duration.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: countdownSecondsRawValue) { _, newValue in
                    let duration = RecordingCountdownDuration(rawValue: newValue) ?? AppPreferences.defaultRecordingCountdownDuration
                    AppPreferences.setCountdownDuration(duration)
                }

                Toggle(isOn: $showRecordingControls) {
                    Text("Show recording controls")
                    Text("Floating timer with pause, restart, discard, and stop. Never appears in the video.")
                }

                Toggle(isOn: $hideNotifications) {
                    Text("Hide notifications while recording")
                    Text("Exclude Notification Center and banners from the recording without changing Focus settings.")
                }

                Toggle(isOn: $hideDesktopIcons) {
                    Text("Hide desktop icons while recording")
                    Text("Exclude Finder’s desktop icons from the recording without changing Finder settings.")
                }
            }

            Section("Auto-Zoom & Export") {
                LabeledContent {
                    Picker("Zoom style", selection: $zoomStyle) {
                        ForEach(ZoomStyle.allCases) { style in
                            Text(style.title).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 210)
                } label: {
                    Text("Zoom style")
                    Text(zoomStyle.subtitle)
                }

                LabeledContent {
                    HStack(spacing: 10) {
                        Slider(
                            value: $zoomLevel,
                            in: ZoomPlannerConfig.minZoomLevel...ZoomPlannerConfig.maxZoomLevel,
                            step: 0.1
                        ) {
                            Text("Zoom level")
                        }
                        .labelsHidden()
                        .frame(width: 140)

                        Text("\(zoomLevel, format: .number.precision(.fractionLength(1)))×")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 36, alignment: .trailing)
                    }
                } label: {
                    Text("Zoom level")
                    Text("Maximum magnification while zoomed in")
                }

                if zoomStyle == .clicks {
                    Picker("Sensitivity", selection: $zoomSensitivityRawValue) {
                        ForEach(ZoomSensitivity.allCases) { sensitivity in
                            Text(sensitivity.title).tag(sensitivity.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Picker("Format", selection: $exportCodecRawValue) {
                    ForEach(RecordingExportCodec.allCases) { codec in
                        Text(codec.title).tag(codec.rawValue)
                    }
                }
                .pickerStyle(.segmented)

                Picker("Resolution", selection: $exportResolutionRawValue) {
                    ForEach(RecordingExportResolution.allCases) { resolution in
                        Text(resolution.title).tag(resolution.rawValue)
                    }
                }
                .pickerStyle(.segmented)

                Toggle(isOn: $frameStyleEnabled) {
                    Text("Background frame & shadow")
                    Text("Add subtle padding, rounded corners, and a gradient backdrop")
                }

                Toggle(isOn: $autoExportOnStop) {
                    Text("Auto-export after stopping")
                    Text("Automatically export a zoomed copy while keeping the raw master")
                }
            }

            Section("Cursor & Events") {
                Picker("Cursor size", selection: $cursorSizeRawValue) {
                    ForEach(RecordingCursorSize.allCases) { size in
                        Text(size.title).tag(size.rawValue)
                    }
                }
                .pickerStyle(.segmented)

                Toggle(isOn: $clickHighlight) {
                    Text("Show click highlight")
                    Text("Draw an animated ripple around mouse clicks")
                }

                Toggle(isOn: $hideIdleCursor) {
                    Text("Hide cursor when idle")
                    Text("Fade out the redrawn pointer when the mouse stops moving")
                }

                LabeledContent {
                    if hasInputMonitoring {
                        Label("Enabled", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                    } else {
                        if requestedInputMonitoring {
                            Button("Open Input Monitoring…", action: InputMonitoringPermission.openSettings)
                        } else {
                            Button("Allow…", action: requestInputMonitoring)
                                .accessibilityLabel("Allow typing timing")
                        }
                    }
                } label: {
                    Text("Typing timing (optional)")
                    Text("Lets auto-zoom follow the text you type. Only key-press timing is recorded, never what you type.")
                    if requestedInputMonitoring && !hasInputMonitoring {
                        Text("Switch on MacSnap in Privacy & Security → Input Monitoring. If it stays off here, quit and reopen MacSnap.")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: SettingsLayout.windowWidth, height: 560)
        .task {
            AppPreferences.syncCountdownPreferenceIfNeeded()
            countdownSecondsRawValue = AppPreferences.recordingCountdownDuration.rawValue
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

    private func requestInputMonitoring() {
        requestedInputMonitoring = true
        InputMonitoringPermission.request()
        hasInputMonitoring = InputMonitoringPermission.isGranted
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
