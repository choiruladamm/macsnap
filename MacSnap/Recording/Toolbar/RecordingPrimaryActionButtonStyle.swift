import SwiftUI

/// Prominent system-red capsule Record button shared by the recording toolbar
/// and the area selection bar.
struct RecordingPrimaryActionButtonStyle: ButtonStyle {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    func makeBody(configuration: Configuration) -> some View {
        RecordingPrimaryActionButtonBody(
            configuration: configuration,
            increasedContrast: colorSchemeContrast == .increased
        )
    }
}

private struct RecordingPrimaryActionButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let increasedContrast: Bool

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var body: some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background {
                Capsule()
                    .fill(Color.red)
                    .overlay {
                        Capsule()
                            .strokeBorder(
                                .white.opacity(increasedContrast ? 0.85 : 0.16),
                                lineWidth: increasedContrast ? 1.5 : 0.5
                            )
                    }
                    .overlay {
                        if isHovering, !configuration.isPressed {
                            Capsule()
                                .fill(.white.opacity(0.1))
                        }
                    }
                    .opacity(configuration.isPressed ? 0.78 : 1)
            }
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(.capsule)
            .onHover { isHovering = $0 }
    }
}
