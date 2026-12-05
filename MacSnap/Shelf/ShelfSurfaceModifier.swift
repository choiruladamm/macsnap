import SwiftUI

/// Applies MacSnap's floating glass panel surface with macOS 15 material fallback,
/// increased-contrast borders, and an active drop-target highlight.
struct ShelfSurfaceModifier: ViewModifier {
    let isDropTargeted: Bool

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: ShelfLayout.panelCornerRadius)

        if #available(macOS 26, *) {
            content
                .glassEffect(.regular, in: shape)
                .clipShape(shape)
                .overlay {
                    if isDropTargeted {
                        shape
                            .strokeBorder(.tint, lineWidth: 2)
                    } else if colorSchemeContrast == .increased {
                        shape
                            .strokeBorder(.separator, lineWidth: 1.5)
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: isDropTargeted)
        } else {
            content
                .background(.regularMaterial, in: shape)
                .clipShape(shape)
                .overlay {
                    if isDropTargeted {
                        shape
                            .strokeBorder(.tint, lineWidth: 2)
                    } else {
                        shape
                            .strokeBorder(.separator, lineWidth: colorSchemeContrast == .increased ? 1.5 : 1)
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: isDropTargeted)
        }
    }
}
