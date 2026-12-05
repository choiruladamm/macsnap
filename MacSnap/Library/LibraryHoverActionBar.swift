import SwiftUI

/// Compact bottom-right glass capsule of quick actions overlaid on a library thumbnail during hover.
struct LibraryHoverActionBar: View {
    let isPinned: Bool
    let onCopy: () -> Void
    let onPin: () -> Void
    let onReveal: () -> Void

    var body: some View {
        if #available(macOS 26, *) {
            actionButtons
                .padding(.horizontal, 4)
                .padding(.vertical, 3)
                .glassEffect(.regular.interactive(), in: .capsule)
        } else {
            actionButtons
                .padding(.horizontal, 4)
                .padding(.vertical, 3)
                .background(.regularMaterial, in: .capsule)
                .overlay {
                    Capsule()
                        .strokeBorder(.separator)
                }
                .shadow(color: .black.opacity(0.22), radius: 4, y: 1)
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 2) {
            Button("Copy", systemImage: "doc.on.doc", action: onCopy)
                .help("Copy Image")
                .frame(width: 26, height: 26)
                .contentShape(.circle)

            Button("Pin", systemImage: isPinned ? "pin.fill" : "pin", action: onPin)
                .help("Pin Floating Capture")
                .frame(width: 26, height: 26)
                .contentShape(.circle)

            Button("Reveal in Finder", systemImage: "folder", action: onReveal)
                .help("Reveal in Finder")
                .frame(width: 26, height: 26)
                .contentShape(.circle)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .foregroundStyle(.primary)
    }
}
