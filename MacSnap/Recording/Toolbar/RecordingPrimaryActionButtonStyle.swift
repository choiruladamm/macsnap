import SwiftUI

/// Prominent yet understated soft-red capsule Record button shared by the recording toolbar
/// and the area selection bar.
struct RecordingPrimaryActionButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    func makeBody(configuration: Configuration) -> some View {
        RecordingPrimaryActionButtonBody(
            configuration: configuration,
            colorScheme: colorScheme,
            increasedContrast: colorSchemeContrast == .increased
        )
    }
}

private struct RecordingPrimaryActionButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let colorScheme: ColorScheme
    let increasedContrast: Bool

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    /// Muted, balanced recording crimson that reads clearly without harsh neon saturation.
    private var fillColor: Color {
        if increasedContrast {
            colorScheme == .dark
                ? Color(red: 0.86, green: 0.26, blue: 0.26)
                : Color(red: 0.76, green: 0.19, blue: 0.20)
        } else {
            colorScheme == .dark
                ? Color(red: 0.82, green: 0.33, blue: 0.33)
                : Color(red: 0.83, green: 0.30, blue: 0.30)
        }
    }

    var body: some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background {
                Capsule()
                    .fill(fillColor)
                    .overlay {
                        Capsule()
                            .strokeBorder(
                                .white.opacity(increasedContrast ? 0.75 : 0.16),
                                lineWidth: increasedContrast ? 1.5 : 0.5
                            )
                    }
                    .overlay {
                        if isHovering, !configuration.isPressed {
                            Capsule()
                                .fill(.white.opacity(0.08))
                        }
                    }
                    .opacity(configuration.isPressed ? 0.8 : 1)
            }
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(.capsule)
            .onHover { isHovering = $0 }
    }
}
