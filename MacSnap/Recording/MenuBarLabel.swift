import SwiftUI

/// Menu bar status item label showing the default MacSnap icon when idle and live recording state + elapsed time while active.
struct MenuBarLabel: View {
    let recordingStore: RecordingCoordinator

    var body: some View {
        switch recordingStore.state {
        case .idle, .selecting:
            Image("MenuBarIcon")
                .accessibilityLabel("MacSnap")
        case let .countdown(remaining, _):
            HStack(spacing: 4) {
                Image(systemName: "record.circle")
                Text(remaining, format: .number)
                    .monospacedDigit()
            }
            .accessibilityLabel("Recording starts in \(remaining)")
        case .starting:
            HStack(spacing: 4) {
                Image(systemName: "record.circle")
                Text("Starting…")
            }
            .accessibilityLabel("Starting recording")
        case .recording:
            HStack(spacing: 4) {
                Image(systemName: "record.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .red)
                Text(recordingStore.formattedElapsedTime)
                    .monospacedDigit()
            }
            .accessibilityLabel("Recording, \(recordingStore.formattedElapsedTime) elapsed")
        case .stopping:
            HStack(spacing: 4) {
                Image(systemName: "record.circle")
                Text("Saving…")
            }
            .accessibilityLabel("Saving recording")
        }
    }
}
