import SwiftUI

/// Compact floating bar of quick actions overlaid on a library thumbnail during hover.
struct LibraryHoverActionBar: View {
    let onCopy: () -> Void
    let onPin: () -> Void
    let onReveal: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            Button("Copy", systemImage: "doc.on.doc", action: onCopy)
                .help("Copy")
                .frame(width: 28, height: 28)
                .contentShape(.rect)

            Button("Pin", systemImage: "pin", action: onPin)
                .help("Pin")
                .frame(width: 28, height: 28)
                .contentShape(.rect)

            Button("Reveal in Finder", systemImage: "folder", action: onReveal)
                .help("Reveal in Finder")
                .frame(width: 28, height: 28)
                .contentShape(.rect)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .foregroundStyle(.primary)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(.thickMaterial, in: .capsule)
        .overlay {
            Capsule()
                .strokeBorder(.primary.opacity(0.16))
        }
        .shadow(color: .black.opacity(0.22), radius: 4, y: 1)
    }
}
