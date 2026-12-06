import SwiftUI

/// Detail area rendering either the date-grouped capture grid, the table list, loading state, or empty states.
struct LibraryContentView: View {
    @Bindable var store: LibraryStore
    let layoutMode: LibraryLayoutMode
    let thumbnailSize: Double
    let hasScreenPermission: Bool
    var captureAreaShortcutDescription: String? = nil
    @Binding var quickLookURL: URL?
    let onEditRecordingURL: (URL) -> Void

    @State private var gridWidth = 0.0
    @FocusState private var isContentFocused: Bool
    @State private var didSetInitialFocus = false
    @Environment(\.undoManager) private var undoManager

    private var columns: [GridItem] {
        [
            GridItem(
                .adaptive(minimum: thumbnailSize, maximum: thumbnailSize * 1.45),
                spacing: LibraryLayout.gridSpacing
            ),
        ]
    }

    private var activeColumnCount: Int {
        switch layoutMode {
        case .grid:
            LibraryLayout.columnCount(forWidth: gridWidth, minColumnWidth: thumbnailSize)
        case .list:
            1
        }
    }

    var body: some View {
        ZStack {
            if !store.filteredItems.isEmpty {
                populatedContent
            } else if !store.hasLoaded {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                LibraryEmptyView(
                    hasAnyCaptures: !store.items.isEmpty,
                    hasScreenPermission: hasScreenPermission,
                    isSearching: store.isSearching,
                    searchText: store.searchText,
                    selectedFilter: store.selectedFilter,
                    captureAreaShortcutDescription: captureAreaShortcutDescription,
                    onCaptureArea: captureArea,
                    onOpenScreenPermission: ScreenPermission.openSettings,
                    onClearSearch: { store.searchText = "" }
                )
                .focusable()
                .focused($isContentFocused)
                .focusEffectDisabled()
            }
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "zZ"), phases: .down) { press in
            handleUndoKeyPress(press)
        }
        .onChange(of: store.filteredItems.isEmpty) { wasEmpty, isEmpty in
            // Keep focus in the content area when trashing the last visible item so ⌘Z still restores it.
            if !wasEmpty, isEmpty, store.searchText.isEmpty, store.canUndoTrash {
                Task { isContentFocused = true }
            }
        }
    }

    private var populatedContent: some View {
        ScrollViewReader { proxy in
            Group {
                switch layoutMode {
                case .grid:
                    gridContent
                case .list:
                    listContent
                }
            }
            .onChange(of: layoutMode) {
                // Switching Grid/List rebuilds the content; hand focus to the new view, not the search field.
                // Wait one runloop turn so the new view exists before focusing it.
                guard store.searchText.isEmpty else { return }
                Task {
                    isContentFocused = true
                }
            }
            .onKeyPress(.return) { openSelectedItems() }
            .onKeyPress(.space) { toggleQuickLook() }
            .onKeyPress(.escape) { dismissQuickLook() }
            .onKeyPress(.delete, phases: .down) { press in
                handleDeleteKeyPress(press)
            }
            .onKeyPress(.deleteForward, phases: .down) { press in
                handleDeleteKeyPress(press)
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "cC"), phases: .down) { press in
                handleCopyKeyPress(press)
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "aA"), phases: .down) { press in
                handleSelectAllKeyPress(press)
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "rR"), phases: .down) { press in
                handleRenameKeyPress(press)
            }
            .onChange(of: store.isRenaming) { wasRenaming, isRenaming in
                if wasRenaming, !isRenaming, store.searchText.isEmpty {
                    Task { isContentFocused = true }
                }
            }
            .onChange(of: store.primarySelectedItemID) { _, newID in
                if let newID {
                    proxy.scrollTo(newID)
                }
                if quickLookURL != nil {
                    quickLookURL = newID
                }
            }
        }
    }

    private var gridContent: some View {
        ScrollView {
            draggableGridStack
                .onGeometryChange(for: Double.self) { geometry in
                    geometry.size.width
                } action: { newWidth in
                    gridWidth = newWidth
                }
                .padding(LibraryLayout.gridPadding)
        }
        .focusable()
        .focused($isContentFocused)
        .focusEffectDisabled()
        .onAppear {
            // Focus the grid only on first appearance; later rebuilds (search results returning
            // or clearing) must not steal focus from the search field.
            guard !didSetInitialFocus else { return }
            didSetInitialFocus = true
            if store.searchText.isEmpty {
                isContentFocused = true
            }
        }
        .onKeyPress(.leftArrow, phases: [.down, .repeat]) { press in
            moveSelectionHorizontally(by: -1, extending: press.modifiers.contains(.shift))
        }
        .onKeyPress(.rightArrow, phases: [.down, .repeat]) { press in
            moveSelectionHorizontally(by: 1, extending: press.modifiers.contains(.shift))
        }
        .onKeyPress(.upArrow, phases: [.down, .repeat]) { press in
            moveSelectionVertically(byRowDelta: -1, extending: press.modifiers.contains(.shift))
        }
        .onKeyPress(.downArrow, phases: [.down, .repeat]) { press in
            moveSelectionVertically(byRowDelta: 1, extending: press.modifiers.contains(.shift))
        }
    }

    @ViewBuilder
    private var draggableGridStack: some View {
        if #available(macOS 26, *) {
            gridSections
                .dragContainer(for: URL.self, itemID: \.self) { draggedIDs in
                    store.dragURLs(for: draggedIDs)
                }
                .dragContainerSelection(store.selectedURLsInDisplayOrder)
        } else {
            gridSections
        }
    }

    @ViewBuilder
    private var gridSections: some View {
        if store.sortOrder.usesDateGroups {
            LazyVStack(alignment: .leading, spacing: LibraryLayout.sectionSpacing) {
                ForEach(store.dateGroups) { group in
                    VStack(alignment: .leading, spacing: 10) {
                        LibraryDateSectionHeader(
                            title: group.title,
                            count: group.items.count
                        )

                        gridItemsView(group.items)
                    }
                }
            }
        } else {
            gridItemsView(store.filteredItems)
        }
    }

    private func gridItemsView(_ items: [CaptureItem]) -> some View {
        LazyVGrid(columns: columns, spacing: LibraryLayout.gridSpacing) {
            ForEach(items) { item in
                LibraryGridItem(
                    item: item,
                    isSelected: store.selectedItemIDs.contains(item.id),
                    isPinned: store.isPinned(item),
                    isRenaming: store.renamingItemID == item.id,
                    renameDraft: $store.renameDraft,
                    showsFileSize: store.sortOrder == .size,
                    actionTargets: store.actionTargets(for: item),
                    customTagNames: store.customTagNames,
                    thumbnailCache: store.thumbnailCache,
                    onSelect: { modifiers in selectItem(item, modifiers: modifiers) },
                    onOpen: { openItems($0) },
                    onOpenInDefaultApp: { store.openInDefaultApp($0) },
                    onEditRecording: { onEditRecordingURL($0.url) },
                    onCopy: { store.copy($0) },
                    onPin: { store.pin($0) },
                    onRename: { store.beginRenaming($0) },
                    onCommitRename: { store.commitRename() },
                    onCancelRename: { store.cancelRenaming() },
                    onToggleTag: { tag, targets in store.toggleTag(tag, for: targets) },
                    onAddCustomTag: { store.beginAddingCustomTag(for: $0) },
                    onReveal: { store.reveal($0) },
                    onTrash: { store.trash($0, undoManager: undoManager) }
                )
                .id(item.id)
            }
        }
    }

    private var listContent: some View {
        LibraryListView(
            items: store.filteredItems,
            selectedItemIDs: $store.selectedItemIDs,
            isFocused: $isContentFocused,
            pinnedURLs: store.pinnedURLs,
            renamingItemID: store.renamingItemID,
            renameDraft: $store.renameDraft,
            showsFileSize: store.sortOrder == .size,
            customTagNames: store.customTagNames,
            thumbnailCache: store.thumbnailCache,
            onOpen: { openItems($0) },
            onOpenInDefaultApp: { store.openInDefaultApp($0) },
            onEditRecording: { onEditRecordingURL($0.url) },
            onCopy: { store.copy($0) },
            onPin: { store.pin($0) },
            onRename: { store.beginRenaming($0) },
            onCommitRename: { store.commitRename() },
            onCancelRename: { store.cancelRenaming() },
            onToggleTag: { tag, targets in store.toggleTag(tag, for: targets) },
            onAddCustomTag: { store.beginAddingCustomTag(for: $0) },
            onReveal: { store.reveal($0) },
            onTrash: { store.trash($0, undoManager: undoManager) }
        )
    }

    private func captureArea() {
        Task { await Screenshot.capture(.area) }
    }

    private func selectItem(_ item: CaptureItem, modifiers: NSEvent.ModifierFlags) {
        if store.isRenaming {
            store.commitRename()
        }
        store.handleClick(on: item, modifiers: modifiers)
        isContentFocused = true
    }

    private func moveSelectionHorizontally(by delta: Int, extending: Bool) -> KeyPress.Result {
        guard !store.isRenaming else { return .ignored }
        store.moveSelectionHorizontally(by: delta, extending: extending)
        return .handled
    }

    private func moveSelectionVertically(byRowDelta rowDelta: Int, extending: Bool) -> KeyPress.Result {
        guard !store.isRenaming else { return .ignored }
        store.moveSelectionVertically(byRowDelta: rowDelta, columns: activeColumnCount, extending: extending)
        return .handled
    }

    private func openSelectedItems() -> KeyPress.Result {
        guard !store.isRenaming else { return .ignored }
        let targets = store.selectedItems
        guard !targets.isEmpty else { return .ignored }
        openItems(targets)
        return .handled
    }

    private func openItems(_ targets: [CaptureItem]) {
        let plan = LibraryOpenPlan.resolve(for: targets)
        if !plan.defaultAppURLs.isEmpty {
            store.openInDefaultApp(plan.defaultAppURLs)
        }
        if let recordingURL = plan.editorRecordingURL {
            onEditRecordingURL(recordingURL)
        }
    }

    private func toggleQuickLook() -> KeyPress.Result {
        guard !store.isRenaming else { return .ignored }
        if quickLookURL != nil {
            quickLookURL = nil
            return .handled
        }
        guard let item = store.primarySelectedItem else { return .ignored }
        quickLookURL = item.url
        return .handled
    }

    private func dismissQuickLook() -> KeyPress.Result {
        guard !store.isRenaming else { return .ignored }
        guard quickLookURL != nil else { return .ignored }
        quickLookURL = nil
        return .handled
    }

    private func handleCopyKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard !store.isRenaming,
              press.modifiers.subtracting(.capsLock) == .command else {
            return .ignored
        }
        let targets = store.selectedItems
        guard !targets.isEmpty else { return .ignored }
        store.copy(targets)
        return .handled
    }

    private func handleSelectAllKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard !store.isRenaming,
              press.modifiers.subtracting(.capsLock) == .command,
              !store.filteredItems.isEmpty else {
            return .ignored
        }
        store.selectAll()
        return .handled
    }

    private func handleRenameKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard !store.isRenaming,
              press.modifiers.subtracting(.capsLock) == [.command, .shift],
              store.selectedItemIDs.count == 1,
              let item = store.primarySelectedItem else {
            return .ignored
        }
        store.beginRenaming(item)
        return .handled
    }

    private func handleDeleteKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard !store.isRenaming else { return .ignored }
        let modifiers = press.modifiers.subtracting(.capsLock)
        guard modifiers.isEmpty || modifiers == .command else {
            return .ignored
        }
        let targets = store.selectedItems
        guard !targets.isEmpty else { return .ignored }
        store.trash(targets, undoManager: undoManager)
        return .handled
    }

    private func handleUndoKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard !store.isRenaming,
              press.modifiers.subtracting(.capsLock) == .command,
              store.canUndoTrash else {
            return .ignored
        }
        if let undoManager, undoManager.canUndo {
            undoManager.undo()
        } else {
            store.undoLastTrash(undoManager: undoManager)
        }
        return .handled
    }
}
