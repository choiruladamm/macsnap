import SwiftUI

/// Card backdrop in the same language as the recording HUD: Liquid Glass on macOS 26+,
/// the regular material before. Both follow light/dark and the accessibility display settings.
struct RecordingPostStopCardBackground: ViewModifier {
    @Environment(\.recordingSurfaceUsesMaterial) private var usesMaterial
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        if #available(macOS 26, *), !usesMaterial {
            content
                .glassEffect(.regular, in: .rect(cornerRadius: 16))
        } else {
            content
                .background(.regularMaterial, in: .rect(cornerRadius: 16))
                .overlay {
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(borderStyle, lineWidth: contrast == .increased ? 1 : 0.5)
                }
        }
    }

    private var borderStyle: AnyShapeStyle {
        if contrast == .increased {
            AnyShapeStyle(.primary.opacity(0.35))
        } else {
            AnyShapeStyle(.separator)
        }
    }
}
