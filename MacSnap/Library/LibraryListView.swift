import SwiftUI

/// Native macOS list presentation for Library captures with a fixed column header bar
/// and system-managed selection styling.
struct LibraryListView: View {
    let items: [CaptureItem]
    @Binding var selectedItemID: URL?
    var isFocused: FocusState<Bool>.Binding
    let pinnedURLs: Set<URL>
    let thumbnailCache: ThumbnailCache
    let onOpen: (CaptureItem) -> Void
    let onCopy: (CaptureItem) -> Void
    let onPin: (CaptureItem) -> Void
    let onReveal: (CaptureItem) -> Void
    let onTrash: (CaptureItem) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Preview")
                    .frame(width: 48, alignment: .leading)
                Text("Title")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("Kind")
                    .frame(width: 100, alignment: .leading)
                Text("Date")
                    .frame(width: 128, alignment: .leading)
                Text("Size")
                    .frame(width: 92, alignment: .trailing)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .accessibilityHidden(true)

            Divider()

            List(items, selection: $selectedItemID) { item in
                LibraryListRow(
                    item: item,
                    isSelected: selectedItemID == item.id,
                    isPinned: pinnedURLs.contains(item.standardizedURL),
                    thumbnailCache: thumbnailCache
                )
                .tag(item.id)
                .accessibilityAction(.default) { onOpen(item) }
                .accessibilityAction(named: "Open") { onOpen(item) }
                .accessibilityAction(named: "Copy") { onCopy(item) }
                .accessibilityAction(named: "Pin") { onPin(item) }
                .accessibilityAction(named: "Reveal in Finder") { onReveal(item) }
                .accessibilityAction(named: "Move to Trash") { onTrash(item) }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .focused(isFocused)
            .contextMenu(forSelectionType: URL.self) { selectedIDs in
                if let item = item(for: selectedIDs) {
                    Button("Open", systemImage: "arrow.up.forward.square") { onOpen(item) }
                    Button("Copy", systemImage: "doc.on.doc") { onCopy(item) }
                    Button("Pin", systemImage: "pin") { onPin(item) }
                    Divider()
                    Button("Reveal in Finder", systemImage: "folder") { onReveal(item) }
                    Divider()
                    Button("Move to Trash", systemImage: "trash", role: .destructive) { onTrash(item) }
                }
            } primaryAction: { selectedIDs in
                if let item = item(for: selectedIDs) {
                    onOpen(item)
                }
            }
        }
    }

    private func item(for selectedIDs: Set<URL>) -> CaptureItem? {
        guard let id = selectedIDs.first else { return nil }
        return items.first { $0.id == id }
    }
}
