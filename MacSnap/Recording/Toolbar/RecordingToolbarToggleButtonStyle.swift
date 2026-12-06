import SwiftUI

/// Compact borderless capsule toggle/action button matching the recording HUD visual language.
struct RecordingToolbarToggleButtonStyle: ButtonStyle {
    var isSelected = false

    func makeBody(configuration: Configuration) -> some View {
        RecordingToolbarToggleButtonBody(configuration: configuration, isSelected: isSelected)
    }
}

private struct RecordingToolbarToggleButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var isHovering = false

    var body: some View {
        configuration.label
            .font(.callout.weight(.medium))
            .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background {
                Capsule()
                    .fill(backgroundColor(isPressed: configuration.isPressed))
                    .overlay {
                        if isSelected, colorSchemeContrast == .increased {
                            Capsule()
                                .strokeBorder(.primary.opacity(0.45), lineWidth: 1)
                        }
                    }
            }
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(.capsule)
            .onHover { isHovering = $0 }
    }

    private func backgroundColor(isPressed: Bool) -> Color {
        if isPressed {
            .primary.opacity(0.2)
        } else if isSelected {
            .primary.opacity(isHovering ? 0.18 : 0.13)
        } else if isHovering {
            .primary.opacity(0.08)
        } else {
            .clear
        }
    }
}
