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

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var isUnavailable: Bool {
        availability == .unavailable
    }

    private var isActive: Bool {
        isEnabled && !isUnavailable
    }

    var body: some View {
        if isUnavailable {
            unavailableControl
        } else {
            availableControl
        }
    }

    private var unavailableControl: some View {
        Menu {
            Text("Microphone access off")
            Text("Enable MacSnap in System Settings → Privacy & Security → Microphone.")
            Divider()
            Button("Open Microphone Settings…", action: onOpenSettings)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "mic.slash")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)

                Text("Mic off")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background {
                Capsule()
                    .strokeBorder(
                        .separator,
                        lineWidth: colorSchemeContrast == .increased ? 1.5 : 0.75
                    )
            }
            .contentShape(.capsule)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Microphone access off · Open Settings…")
        .accessibilityLabel("Microphone unavailable")
        .accessibilityValue("Access denied")
        .accessibilityHint("Opens options to enable microphone access in System Settings")
    }

    private var availableControl: some View {
        HStack(spacing: 1) {
            Button(action: onToggle) {
                HStack(spacing: 5) {
                    Image(systemName: isEnabled ? "mic.fill" : "mic.slash")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))

                    if isActive, availability == .available {
                        RecordingMicLevelBarsView(level: level)
                    }
                }
            }
            .buttonStyle(RecordingToolbarToggleButtonStyle(isSelected: isActive))
            .help(isEnabled ? "Microphone: On" : "Microphone: Off")
            .accessibilityLabel("Microphone")
            .accessibilityValue(isEnabled ? "On" : "Off")

            Menu {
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
            .help("Choose microphone")
            .accessibilityLabel("Microphone input device")
        }
    }
}
