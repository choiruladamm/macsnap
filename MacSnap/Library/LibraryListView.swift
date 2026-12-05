import SwiftUI

/// Table-style list presentation for Library captures with a fixed column header bar.
struct LibraryListView: View {
    let items: [CaptureItem]
    let selectedItemID: URL?
    let pinnedURLs: Set<URL>
    let thumbnailCache: ThumbnailCache
    let onSelect: (CaptureItem) -> Void
    let onOpen: (CaptureItem) -> Void
    let onCopy: (CaptureItem) -> Void
    let onPin: (CaptureItem) -> Void
    let onReveal: (CaptureItem) -> Void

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
            .padding(.horizontal, 22)
            .padding(.vertical, 8)
            .accessibilityHidden(true)

            Divider()

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        LibraryListRow(
                            item: item,
                            isSelected: selectedItemID == item.id,
                            isPinned: pinnedURLs.contains(item.standardizedURL),
                            isAlternateRow: index.isMultiple(of: 2),
                            thumbnailCache: thumbnailCache,
                            onSelect: { onSelect(item) },
                            onOpen: { onOpen(item) },
                            onCopy: { onCopy(item) },
                            onPin: { onPin(item) },
                            onReveal: { onReveal(item) }
                        )
                        .id(item.id)
                    }
                }
                .padding(.vertical, 8)
            }
        }
    }
}
