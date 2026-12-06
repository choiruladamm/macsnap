import SwiftUI

/// Floating non-activating recording start toolbar (like macOS ⌘⇧5).
///
/// Pure value view so it can be rendered offscreen for any state; `RecordingToolbarHostView`
/// binds it to live preferences and microphone telemetry.
struct RecordingToolbarView: View {
    struct Actions {
        var onSelectMode: (RecordingSourceMode) -> Void = { _ in }
        var onToggleMicrophone: () -> Void = {}
        var onSelectMicrophoneDevice: (String?) -> Void = { _ in }
        var onOpenMicrophoneSettings: () -> Void = {}
        var onToggleSystemAudio: () -> Void = {}
        var onSelectCountdown: (RecordingCountdownDuration) -> Void = { _ in }
        var onSelectZoomStyle: (ZoomStyle) -> Void = { _ in }
        var onToggleShowRecordingControls: () -> Void = {}
        var onToggleHideNotifications: () -> Void = {}
        var onToggleHideDesktopIcons: () -> Void = {}
        var onToggleShowKeyboardShortcuts: () -> Void = {}
        var onRecord: () -> Void = {}
        var onClose: () -> Void = {}
    }

    let state: RecordingToolbarState
    var actions = Actions()

    var body: some View {
        VStack(spacing: 6) {
            if state.diskSpaceStatus.showsWarning {
                RecordingDiskSpaceWarningView(status: state.diskSpaceStatus)
            }

            toolbarBar
        }
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recording toolbar")
    }

    private var toolbarBar: some View {
        HStack(spacing: 4) {
            Button("Close", systemImage: "xmark", action: actions.onClose)
                .labelStyle(.iconOnly)
                .buttonStyle(RecordingHUDButtonStyle())
                .help("Close recording toolbar (Esc)")
                .accessibilityLabel("Close recording toolbar")
                .padding(.leading, 6)

            Divider()
                .frame(height: 18)
                .padding(.horizontal, 3)

            RecordingToolbarModePicker(
                selection: state.mode,
                onSelect: actions.onSelectMode
            )

            Divider()
                .frame(height: 18)
                .padding(.horizontal, 3)

            RecordingToolbarMicControl(
                isEnabled: state.isMicrophoneEnabled,
                availability: state.microphoneAvailability,
                level: state.microphoneLevel,
                selectedDeviceID: state.selectedMicrophoneDeviceID,
                devices: state.availableMicrophones,
                onToggle: actions.onToggleMicrophone,
                onSelectDevice: actions.onSelectMicrophoneDevice,
                onOpenSettings: actions.onOpenMicrophoneSettings
            )

            Button(action: actions.onToggleSystemAudio) {
                Image(systemName: state.isSystemAudioEnabled ? "speaker.wave.2.fill" : "speaker.slash")
                    .font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(RecordingToolbarToggleButtonStyle(isSelected: state.isSystemAudioEnabled))
            .help(state.isSystemAudioEnabled ? "System audio: On" : "System audio: Off")
            .accessibilityLabel("System audio")
            .accessibilityValue(state.isSystemAudioEnabled ? "On" : "Off")

            Menu {
                ForEach(RecordingCountdownDuration.allCases) { duration in
                    Button {
                        actions.onSelectCountdown(duration)
                    } label: {
                        if state.countdownDuration == duration {
                            Label(duration.title, systemImage: "checkmark")
                        } else {
                            Text(duration.title)
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "timer")
                        .font(.system(size: 12, weight: .semibold))
                    Text(state.countdownDuration.shortTitle)
                        .font(.callout.weight(.medium))
                        .monospacedDigit()
                }
                .foregroundStyle(state.countdownDuration.isEnabled ? .primary : .secondary)
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background {
                    Capsule()
                        .fill(.primary.opacity(state.countdownDuration.isEnabled ? 0.1 : 0))
                }
                .contentShape(.capsule)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Countdown: \(state.countdownDuration.title)")
            .accessibilityLabel("Countdown")
            .accessibilityValue(state.countdownDuration.title)

            Menu {
                Section("Auto-Zoom Style") {
                    ForEach(ZoomStyle.allCases) { style in
                        Button {
                            actions.onSelectZoomStyle(style)
                        } label: {
                            if state.zoomStyle == style {
                                Label(style.title, systemImage: "checkmark")
                            } else {
                                Text(style.title)
                            }
                        }
                    }
                }

                Divider()

                Button(action: actions.onToggleShowRecordingControls) {
                    if state.showRecordingControls {
                        Label("Show Recording Controls", systemImage: "checkmark")
                    } else {
                        Text("Show Recording Controls")
                    }
                }

                Divider()

                Button(action: actions.onToggleHideNotifications) {
                    if state.hideNotifications {
                        Label("Hide Notifications", systemImage: "checkmark")
                    } else {
                        Text("Hide Notifications")
                    }
                }

                Button(action: actions.onToggleHideDesktopIcons) {
                    if state.hideDesktopIcons {
                        Label("Hide Desktop Icons", systemImage: "checkmark")
                    } else {
                        Text("Hide Desktop Icons")
                    }
                }

                Divider()

                Section("Keyboard Shortcuts") {
                    Button(action: actions.onToggleShowKeyboardShortcuts) {
                        if state.showKeyboardShortcuts {
                            Label("Show Keyboard Shortcuts in Recordings", systemImage: "checkmark")
                        } else {
                            Text("Show Keyboard Shortcuts in Recordings")
                        }
                    }
                    .accessibilityLabel("Show keyboard shortcuts in recordings")
                    .accessibilityValue(state.showKeyboardShortcuts ? "On" : "Off")
                    .accessibilityHint("Records Command or Control shortcuts and navigation keys only. Plain typing, Option characters, bare Delete, and password fields are never recorded.")

                    Text("⌘/⌃ shortcuts & navigation keys only — never plain typing or Option characters.")
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Options")
                        .font(.callout.weight(.medium))
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 8)
                .frame(height: 28)
                .contentShape(.capsule)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Recording options")
            .accessibilityLabel("Recording options")

            Divider()
                .frame(height: 18)
                .padding(.horizontal, 3)

            Button(action: actions.onRecord) {
                HStack(spacing: 5) {
                    Image(systemName: "record.circle.fill")
                        .font(.system(size: 12, weight: .bold))
                    Text("Record")
                }
            }
            .buttonStyle(RecordingPrimaryActionButtonStyle())
            .help("Start \(state.mode.title.lowercased()) recording (Return)")
            .accessibilityLabel("Start recording")
            .padding(.trailing, 7)
        }
        .frame(height: 44)
        .fixedSize()
        .modifier(RecordingHUDBackground())
        // Drag empty toolbar areas to move the panel; buttons keep their own clicks.
        .gesture(WindowDragGesture())
        .allowsWindowActivationEvents()
    }
}
