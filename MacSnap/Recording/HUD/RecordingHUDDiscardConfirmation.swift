import SwiftUI

/// Alert-style popover shown from the HUD's trash button before a take is deleted.
/// Keep Recording is the default (Return); Discard is the destructive choice.
struct RecordingHUDDiscardConfirmation: View {
    let onKeep: () -> Void
    let onDiscard: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "trash.circle.fill")
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: 34))
                .foregroundStyle(.red)
                .accessibilityHidden(true)

            VStack(spacing: 4) {
                Text("Discard This Recording?")
                    .font(.headline)
                Text("Everything recorded so far will be deleted. This can’t be undone.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.center)

            HStack(spacing: 8) {
                Button(action: onKeep) {
                    Text("Keep Recording")
                        .frame(maxWidth: .infinity)
                }
                .keyboardShortcut(.defaultAction)

                Button(role: .destructive, action: onDiscard) {
                    Text("Discard")
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity)
                }
            }
            .controlSize(.large)
        }
        .padding(16)
        .frame(width: 280)
    }
}
