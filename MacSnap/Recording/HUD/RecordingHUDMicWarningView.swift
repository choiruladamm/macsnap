import SwiftUI

/// Compact HUD warning shown when the active microphone is silent for 5 seconds, muted, or disconnected.
/// Includes an inline menu to switch to another microphone input device without stopping the recording.
struct RecordingHUDMicWarningView: View {
    let selectedDeviceID: String?
    let devices: [RecordingAudioInputDevice]
    let onSelectDevice: (String?) -> Void

    var body: some View {
        HStack(spacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: "mic.slash.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)

                Text("No microphone input")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Warning: No microphone input")

            Divider()
                .frame(height: 12)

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
                            let label = device.isDefault ? "\(device.name) (Default)" : device.name
                            if selectedDeviceID == device.id {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } else {
                    Divider()

                    Text("No microphones found")
                }
            } label: {
                Text("Switch Mic")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.tint)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .fixedSize()
            .help("Choose another microphone input device")
            .accessibilityLabel("Switch microphone")
            .accessibilityHint("Choose another microphone input device")
        }
        .padding(.horizontal, 11)
        .frame(height: 28)
        .fixedSize()
        .modifier(RecordingHUDBackground())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Microphone warning")
    }
}
