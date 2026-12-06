import SwiftUI

/// Initial floating prompt shown before the user drags a recording area selection.
struct RecordingAreaInitialPromptView: View {
    let hasLastArea: Bool
    let onUseLastArea: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text("Drag to select recording area · Esc to cancel")
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)

            if hasLastArea {
                Divider()
                    .frame(height: 16)

                Button("Use Last Area", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90", action: onUseLastArea)
                    .buttonStyle(RecordingToolbarToggleButtonStyle(isSelected: true))
                    .help("Restore the last recording area on this display")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
        .fixedSize()
        .modifier(RecordingHUDBackground())
        .accessibilityElement(children: .contain)
    }
}
