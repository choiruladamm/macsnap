import SwiftUI

/// Live pixel dimension badge displayed next to the active recording area selection.
struct RecordingAreaSizePillView: View {
    let pixelWidth: Int
    let pixelHeight: Int

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.recordingSurfaceUsesMaterial) private var usesMaterial

    var body: some View {
        Text(verbatim: "\(pixelWidth) × \(pixelHeight)")
            .font(.caption.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .modifier(RecordingHUDBackground())
            .overlay {
                if colorSchemeContrast == .increased, usesMaterial {
                    Capsule()
                        .strokeBorder(.primary.opacity(0.6), lineWidth: 1.5)
                }
            }
            .fixedSize()
            .accessibilityLabel("Selection size \(pixelWidth) by \(pixelHeight) pixels")
    }
}
