import SwiftUI

/// Popover shown from the HUD's trash button before a take is deleted.
struct RecordingHUDDiscardConfirmation: View {
    let onKeep: () -> Void
    let onDiscard: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Discard recording?")
                    .font(.headline)
                Text("This take will be deleted.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Keep Recording", action: onKeep)
                    .keyboardShortcut(.defaultAction)
                Button("Discard", role: .destructive, action: onDiscard)
            }
        }
        .padding(14)
        .frame(width: 260)
    }
}
