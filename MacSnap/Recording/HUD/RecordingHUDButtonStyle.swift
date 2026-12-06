import SwiftUI

/// Borderless 28 pt icon button with a hover and press highlight, like controls in system HUDs.
/// The prominent variant is a solid circle used for Stop.
struct RecordingHUDButtonStyle: ButtonStyle {
    var isProminent = false

    func makeBody(configuration: Configuration) -> some View {
        RecordingHUDButtonBody(configuration: configuration, isProminent: isProminent)
    }
}

private struct RecordingHUDButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let isProminent: Bool

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var body: some View {
        configuration.label
            .font(.system(size: isProminent ? 11 : 13, weight: .semibold))
            .foregroundStyle(isProminent ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor)) : AnyShapeStyle(.primary))
            .frame(width: 28, height: 28)
            .background {
                if isProminent {
                    Circle()
                        .fill(Color(nsColor: .labelColor))
                        .padding(2)
                        .opacity(configuration.isPressed ? 0.7 : 1)
                } else {
                    Circle()
                        .fill(.primary.opacity(configuration.isPressed ? 0.18 : (isHovering ? 0.1 : 0)))
                }
            }
            .opacity(isEnabled ? 1 : 0.35)
            .contentShape(.circle)
            .onHover { isHovering = $0 }
    }
}
