import SwiftUI

/// Native inline picker content for the recording toolbar's microphone input menu.
///
/// Lists each connected microphone once (annotating the macOS default with "(Default)") so the
/// default device never appears twice alongside a separate "System Default" row.
struct RecordingToolbarMicMenuContent: View {
    static let permissionNote = "Access is requested when recording starts."

    let availability: RecordingMicrophoneAvailability
    let selectedDeviceID: String?
    let devices: [RecordingAudioInputDevice]
    let onSelectDevice: (String?) -> Void

    var body: some View {
        if devices.isEmpty {
            Picker("Microphone", selection: emptySelectionBinding) {
                Text("System Default")
                    .tag("")
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } else {
            Picker("Microphone", selection: selectedDeviceBinding) {
                ForEach(devices) { device in
                    Text(Self.displayTitle(for: device))
                        .tag(device.id)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }

        if availability == .notDetermined {
            // Native section header renders with readable secondary label contrast instead of disabled text.
            Section(Self.permissionNote) {}
        }
    }

    static func displayTitle(for device: RecordingAudioInputDevice) -> String {
        device.isDefault ? "\(device.name) (Default)" : device.name
    }

    private var emptySelectionBinding: Binding<String> {
        Binding(
            get: { "" },
            set: { _ in onSelectDevice(nil) }
        )
    }

    private var selectedDeviceBinding: Binding<String> {
        Binding(
            get: {
                RecordingAudioInputDevice.effectiveDeviceID(savedID: selectedDeviceID, devices: devices) ?? ""
            },
            set: { newID in
                guard let picked = devices.first(where: { $0.id == newID }) else {
                    onSelectDevice(nil)
                    return
                }
                onSelectDevice(picked.isDefault ? nil : picked.id)
            }
        )
    }
}
