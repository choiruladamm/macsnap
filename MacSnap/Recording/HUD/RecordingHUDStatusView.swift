import SwiftUI

/// Leading part of the recording HUD: pulsing red dot plus elapsed time, or a spinner while starting.
struct RecordingHUDStatusView: View {
    let status: RecordingHUDView.Status
    let elapsedTime: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsed = false

    var body: some View {
        HStack(spacing: 7) {
            switch status {
            case .starting:
                ProgressView()
                    .controlSize(.small)
                Text("Starting")
                    .foregroundStyle(.secondary)
            case .recording, .paused:
                Circle()
                    .fill(status == .recording ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .frame(width: 8, height: 8)
                    // Pulse by size at full opacity: fading to 35% over the dark glass read as maroon.
                    .scaleEffect(status == .recording && isPulsed ? 0.7 : 1)
                Text(elapsedTime)
                    .monospacedDigit()
                    .foregroundStyle(status == .paused ? .secondary : .primary)
            }
        }
        .font(.system(size: 13, weight: .medium))
        .frame(minWidth: 60, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .task(id: status == .recording && !reduceMotion) {
            guard status == .recording, !reduceMotion else {
                isPulsed = false
                return
            }
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                isPulsed = true
            }
        }
    }

    private var accessibilityText: String {
        switch status {
        case .starting: "Starting recording"
        case .recording: "Recording, \(elapsedTime)"
        case .paused: "Paused, \(elapsedTime)"
        }
    }
}
