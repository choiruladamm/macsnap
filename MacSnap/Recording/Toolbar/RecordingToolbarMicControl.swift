import SwiftUI

/// Combined Microphone toggle, live level meter, and input device menu for the recording toolbar.
struct RecordingToolbarMicControl: View {
    let isEnabled: Bool
    let availability: RecordingMicrophoneAvailability
    let level: Double
    let selectedDeviceID: String?
    let devices: [RecordingAudioInputDevice]
    let onToggle: () -> Void
    let onSelectDevice: (String?) -> Void
    let onOpenSettings: () -> Void

    private var isUnavailable: Bool {
        availability == .unavailable
    }

    private var isActive: Bool {
        isEnabled && !isUnavailable
    }

    var body: some View {
        HStack(spacing: 1) {
            Button(action: onToggle) {
                HStack(spacing: 5) {
                    Image(systemName: micSymbolName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(iconStyle)

                    if isActive, availability == .available {
                        RecordingMicLevelBarsView(level: level)
                    }
                }
            }
            .buttonStyle(RecordingToolbarToggleButtonStyle(isSelected: isActive))
            .disabled(isUnavailable)
            .help(toggleTooltip)
            .accessibilityLabel(toggleAccessibilityLabel)
            .accessibilityValue(toggleAccessibilityValue)

            Menu {
                if isUnavailable {
                    Text("Microphone access is off")
                    Text("Enable MacSnap in System Settings → Privacy & Security → Microphone.")
                    Divider()
                    Button("Open Microphone Settings…", action: onOpenSettings)
                } else {
                    Button {
                        onSelectDevice(nil)
                    } label: {
                        if selectedDeviceID == nil {
                            Label("System Default", systemImage: "checkmark")
                        } else {
                            Text("System Default")
                        }
                    }

                    if !devices.isEmpty {
                        Divider()
                        ForEach(devices) { device in
                            Button {
                                onSelectDevice(device.id)
                            } label: {
                                let title = device.isDefault ? "\(device.name) (Default)" : device.name
                                if selectedDeviceID == device.id {
                                    Label(title, systemImage: "checkmark")
                                } else {
                                    Text(title)
                                }
                            }
                        }
                    }

                    if availability == .notDetermined {
                        Divider()
                        Text("Access is requested when recording starts.")
                    }
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 28)
                    .contentShape(.rect)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(isUnavailable ? "Microphone unavailable" : "Choose microphone")
            .accessibilityLabel("Microphone input device")
        }
    }

    private var micSymbolName: String {
        if isUnavailable {
            "mic.slash"
        } else if isEnabled {
            "mic.fill"
        } else {
            "mic.slash"
        }
    }

    private var iconStyle: AnyShapeStyle {
        if isUnavailable {
            AnyShapeStyle(.secondary)
        } else if isEnabled {
            AnyShapeStyle(.primary)
        } else {
            AnyShapeStyle(.secondary)
        }
    }

    private var toggleTooltip: String {
        if isUnavailable {
            "Microphone unavailable — enable MacSnap in System Settings → Privacy & Security → Microphone"
        } else if isEnabled {
            "Microphone: On"
        } else {
            "Microphone: Off"
        }
    }

    private var toggleAccessibilityLabel: String {
        isUnavailable ? "Microphone unavailable" : "Microphone"
    }

    private var toggleAccessibilityValue: String {
        if isUnavailable {
            "Access denied"
        } else {
            isEnabled ? "On" : "Off"
        }
    }
}
