import SwiftUI

/// Capsule backdrop for the recording HUD: Liquid Glass on macOS 26+, the regular material before.
/// Both follow light/dark, Increase Contrast and Reduce Transparency automatically.
struct RecordingHUDBackground: ViewModifier {
    @Environment(\.recordingSurfaceUsesMaterial) private var usesMaterial

    func body(content: Content) -> some View {
        if #available(macOS 26, *), !usesMaterial {
            content
                .glassEffect(.regular, in: .capsule)
        } else {
            content
                .background(.regularMaterial, in: .capsule)
                .overlay {
                    Capsule()
                        .strokeBorder(.separator, lineWidth: 0.5)
                }
        }
    }
}
