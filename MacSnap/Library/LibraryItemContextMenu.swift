import SwiftUI

/// Shared context menu for single or multi-selected captures in both Grid and List views.
struct LibraryItemContextMenu: View {
    let items: [CaptureItem]
    let onOpen: ([CaptureItem]) -> Void
    let onCopy: ([CaptureItem]) -> Void
    let onPin: ([CaptureItem]) -> Void
    let onRename: (CaptureItem) -> Void
    let onReveal: ([CaptureItem]) -> Void
    let onTrash: ([CaptureItem]) -> Void

    private var count: Int { items.count }
    private var isBulk: Bool { count > 1 }

    var body: some View {
        if !items.isEmpty {
            Button(
                isBulk ? "Open \(count) Items" : "Open",
                systemImage: "arrow.up.forward.square"
            ) {
                onOpen(items)
            }
            Button(
                isBulk ? "Copy \(count) Images" : "Copy",
                systemImage: "doc.on.doc"
            ) {
                onCopy(items)
            }
            Button(
                isBulk ? "Pin \(count) Captures" : "Pin",
                systemImage: "pin"
            ) {
                onPin(items)
            }
            if !isBulk, let single = items.first {
                Button("Rename", systemImage: "pencil") {
                    onRename(single)
                }
            }
            Divider()
            Button(
                isBulk ? "Reveal \(count) in Finder" : "Reveal in Finder",
                systemImage: "folder"
            ) {
                onReveal(items)
            }
            Divider()
            Button(
                isBulk ? "Move \(count) Items to Trash" : "Move to Trash",
                systemImage: "trash",
                role: .destructive
            ) {
                onTrash(items)
            }
        }
    }
}
