import SwiftUI

/// Compact bottom-right glass capsule of quick actions overlaid on a library thumbnail during hover.
struct LibraryHoverActionBar: View {
    let isPinned: Bool
    var allowsPin = true
    var targetCount = 1
    let onCopy: () -> Void
    let onPin: () -> Void
    let onReveal: () -> Void
    let onTrash: () -> Void

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    nonisolated static func trashLabel(for targetCount: Int) -> String {
        targetCount > 1 ? "Move \(targetCount) Items to Trash" : "Move to Trash"
    }

    var body: some View {
        if #available(macOS 26, *) {
            actionButtons
                .padding(.horizontal, 4)
                .padding(.vertical, 3)
                .glassEffect(.regular.interactive(), in: .capsule)
                .overlay {
                    if colorSchemeContrast == .increased {
                        Capsule()
                            .strokeBorder(.separator, lineWidth: 1.5)
                    }
                }
        } else {
            actionButtons
                .padding(.horizontal, 4)
                .padding(.vertical, 3)
                .background(.regularMaterial, in: .capsule)
                .overlay {
                    Capsule()
                        .strokeBorder(.separator, lineWidth: colorSchemeContrast == .increased ? 1.5 : 1)
                }
                .shadow(color: .black.opacity(0.22), radius: 4, y: 1)
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 2) {
            Button(allowsPin ? "Copy Image" : "Copy File", systemImage: "doc.on.doc", action: onCopy)
                .help(allowsPin ? "Copy Image" : "Copy File")
                .frame(width: 26, height: 26)
                .contentShape(.circle)

            if allowsPin {
                Button("Pin Capture", systemImage: isPinned ? "pin.fill" : "pin", action: onPin)
                    .help("Pin Floating Capture")
                    .frame(width: 26, height: 26)
                    .contentShape(.circle)
            }

            Button("Reveal in Finder", systemImage: "folder", action: onReveal)
                .help("Reveal in Finder")
                .frame(width: 26, height: 26)
                .contentShape(.circle)

            let trashTitle = Self.trashLabel(for: targetCount)
            Button(trashTitle, systemImage: "trash", role: .destructive, action: onTrash)
                .help(trashTitle)
                .accessibilityLabel(trashTitle)
                .frame(width: 26, height: 26)
                .contentShape(.circle)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .foregroundStyle(.primary)
    }
}
