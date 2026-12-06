import SwiftUI

/// Native macOS list presentation for Library captures with a fixed column header bar
/// and system-managed selection styling.
struct LibraryListView: View {
    let items: [CaptureItem]
    @Binding var selectedItemIDs: Set<URL>
    var isFocused: FocusState<Bool>.Binding
    let pinnedURLs: Set<URL>
    let renamingItemID: URL?
    @Binding var renameDraft: String
    let showsFileSize: Bool
    let customTagNames: [String]
    let thumbnailCache: ThumbnailCache
    let onOpen: ([CaptureItem]) -> Void
    let onOpenInDefaultApp: ([CaptureItem]) -> Void
    let onEditRecording: (CaptureItem) -> Void
    let onCopy: ([CaptureItem]) -> Void
    let onPin: ([CaptureItem]) -> Void
    let onRename: (CaptureItem) -> Void
    let onCommitRename: () -> Void
    let onCancelRename: () -> Void
    let onToggleTag: (String, [CaptureItem]) -> Void
    let onAddCustomTag: ([CaptureItem]) -> Void
    let onReveal: ([CaptureItem]) -> Void
    let onTrash: ([CaptureItem]) -> Void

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

            List(items, selection: $selectedItemIDs) { item in
                let targets = actionTargets(for: item)
                LibraryListRow(
                    item: item,
                    isSelected: selectedItemIDs.contains(item.id),
                    isPinned: pinnedURLs.contains(item.standardizedURL),
                    isRenaming: renamingItemID == item.id,
                    renameDraft: $renameDraft,
                    showsFileSize: showsFileSize,
                    thumbnailCache: thumbnailCache,
                    onCommitRename: onCommitRename,
                    onCancelRename: onCancelRename
                )
                .tag(item.id)
                .accessibilityAction(.default) { onOpen(targets) }
                .accessibilityAction(named: item.canEditInRecordingEditor ? "Open in Default App" : "Open") {
                    onOpenInDefaultApp(targets)
                }
                .accessibilityAction(named: "Edit Recording") {
                    if item.canEditInRecordingEditor { onEditRecording(item) }
                }
                .accessibilityAction(named: "Copy") { onCopy(targets) }
                .accessibilityAction(named: "Pin") { onPin(targets) }
                .accessibilityAction(named: "Rename") { onRename(item) }
                .accessibilityAction(named: "Reveal in Finder") { onReveal(targets) }
                .accessibilityAction(named: "Move to Trash") { onTrash(targets) }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .focused(isFocused)
            .contextMenu(forSelectionType: URL.self) { selectedIDs in
                LibraryItemContextMenu(
                    items: resolvedItems(for: selectedIDs),
                    customTagNames: customTagNames,
                    onOpenInDefaultApp: onOpenInDefaultApp,
                    onEditRecording: onEditRecording,
                    onCopy: onCopy,
                    onPin: onPin,
                    onRename: onRename,
                    onToggleTag: onToggleTag,
                    onAddCustomTag: onAddCustomTag,
                    onReveal: onReveal,
                    onTrash: onTrash
                )
            } primaryAction: { selectedIDs in
                guard renamingItemID == nil else { return }
                let targets = resolvedItems(for: selectedIDs)
                if !targets.isEmpty {
                    onOpen(targets)
                }
            }
        }
    }

    private func actionTargets(for item: CaptureItem) -> [CaptureItem] {
        if selectedItemIDs.contains(item.id), selectedItemIDs.count > 1 {
            items.filter { selectedItemIDs.contains($0.id) }
        } else {
            [item]
        }
    }

    private func resolvedItems(for ids: Set<URL>) -> [CaptureItem] {
        guard !ids.isEmpty else { return [] }
        return items.filter { ids.contains($0.id) }
    }
}
