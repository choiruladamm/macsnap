import SwiftUI

/// Menu content shown when microphone permission is denied or restricted.
struct RecordingToolbarMicUnavailableMenuContent: View {
    let onOpenSettings: () -> Void

    var body: some View {
        Section("Microphone access off") {
            Button(action: onOpenSettings) {
                Text("Open Microphone Settings…")
                Text("Enable MacSnap in Privacy & Security → Microphone")
            }
        }
    }
}
