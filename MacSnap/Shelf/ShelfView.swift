import SwiftUI
import UniformTypeIdentifiers

/// Root SwiftUI view hosted inside `ShelfPanel` for holding and dragging file references.
struct ShelfView: View {
    @Bindable var store: ShelfStore
    let onClose: () -> Void
    let onPanelLayoutNeeded: () -> Void
    var onDragEnded: () -> Void = {}

    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            ShelfHeaderView(
                itemCount: store.count,
                dockedEdge: store.dockedEdge,
                onToggleEdge: store.toggleEdge,
                onClose: onClose,
                onDragEnded: onDragEnded
            )

            Divider()

            if store.isEmpty {
                ShelfEmptyView(isDropTargeted: isDropTargeted)
            } else {
                itemsList
            }

            if !store.isEmpty {
                Divider()

                ShelfFooterView(
                    existingCount: store.existingItems.count,
                    missingCount: store.missingCount,
                    dragEntriesProvider: buildDragAllEntries,
                    onRemoveMissing: removeMissingItems,
                    onClear: store.clear
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(ShelfSurfaceModifier(isDropTargeted: isDropTargeted))
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handleDrop)
        .onChange(of: store.count) {
            onPanelLayoutNeeded()
        }
        .onChange(of: store.dockedEdge) {
            onPanelLayoutNeeded()
        }
    }

    private var itemsList: some View {
        ScrollView {
            LazyVStack(spacing: ShelfLayout.itemSpacing) {
                ForEach(store.items) { item in
                    ShelfItemRow(
                        item: item,
                        thumbnailCache: store.thumbnailCache,
                        onOpen: { store.open(item) },
                        onCopy: { store.copyFileReference(item) },
                        onReveal: { store.revealInFinder(item) },
                        onRemove: { store.remove(item) }
                    )
                }
            }
            .padding(ShelfLayout.contentPadding)
        }
        .overlay(alignment: .bottom) {
            if isDropTargeted {
                Label("Drop to Add", systemImage: "plus.circle.fill")
                    .font(.caption)
                    .bold()
                    .foregroundStyle(.tint)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: .capsule)
                    .overlay {
                        Capsule()
                            .strokeBorder(.tint, lineWidth: 1)
                    }
                    .padding(.bottom, 8)
                    .allowsHitTesting(false)
            }
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let eligibleProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !eligibleProviders.isEmpty else { return false }

        Task {
            _ = await store.add(from: eligibleProviders)
        }
        return true
    }

    private func buildDragAllEntries() -> [(url: URL, image: NSImage)] {
        let validURLs = store.validDragURLs(for: store.items)
        let validSet = Set(validURLs)
        return store.items.compactMap { item in
            guard validSet.contains(item.url) else { return nil }
            return (url: item.url, image: store.thumbnailCache.dragImage(for: item))
        }
    }

    private func removeMissingItems() {
        _ = store.removeMissing()
    }
}
