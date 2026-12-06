import SwiftUI

/// Detail area rendering either the date-grouped capture grid, the table list, loading state, or empty states.
struct LibraryContentView: View {
    @Bindable var store: LibraryStore
    let layoutMode: LibraryLayoutMode
    let thumbnailSize: Double
    let hasScreenPermission: Bool
    @Binding var quickLookURL: URL?

    @State private var gridWidth = 0.0
    @FocusState private var isContentFocused: Bool
    @State private var didSetInitialFocus = false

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
                ScrollViewReader { proxy in
                    Group {
                        switch layoutMode {
                        case .grid:
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: LibraryLayout.sectionSpacing) {
                                    ForEach(store.dateGroups) { group in
                                        VStack(alignment: .leading, spacing: 10) {
                                            LibraryDateSectionHeader(
                                                title: group.title,
                                                count: group.items.count
                                            )

                                            LazyVGrid(columns: columns, spacing: LibraryLayout.gridSpacing) {
                                                ForEach(group.items) { item in
                                                    LibraryGridItem(
                                                        item: item,
                                                        isSelected: store.selectedItemID == item.id,
                                                        isPinned: store.isPinned(item),
                                                        thumbnailCache: store.thumbnailCache,
                                                        onSelect: { selectItem(item) },
                                                        onOpen: { store.open(item) },
                                                        onCopy: { store.copy(item) },
                                                        onPin: { store.pin(item) },
                                                        onReveal: { store.reveal(item) }
                                                    )
                                                    .id(item.id)
                                                }
                                            }
                                        }
                                    }
                                }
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
                            .onKeyPress(.leftArrow) { moveSelectionHorizontally(by: -1) }
                            .onKeyPress(.rightArrow) { moveSelectionHorizontally(by: 1) }
                            .onKeyPress(.upArrow) { moveSelectionVertically(byRowDelta: -1) }
                            .onKeyPress(.downArrow) { moveSelectionVertically(byRowDelta: 1) }

                        case .list:
                            LibraryListView(
                                items: store.filteredItems,
                                selectedItemID: $store.selectedItemID,
                                isFocused: $isContentFocused,
                                pinnedURLs: store.pinnedURLs,
                                thumbnailCache: store.thumbnailCache,
                                onOpen: store.open,
                                onCopy: store.copy,
                                onPin: store.pin,
                                onReveal: store.reveal
                            )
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
                    .onKeyPress(.return) { openSelectedItem() }
                    .onKeyPress(.space) { toggleQuickLook() }
                    .onKeyPress(.escape) { dismissQuickLook() }
                    .onKeyPress(characters: CharacterSet(charactersIn: "cC"), phases: .down) { press in
                        handleCopyKeyPress(press)
                    }
                    .onChange(of: store.selectedItemID) { _, newID in
                        if let newID {
                            proxy.scrollTo(newID)
                        }
                        if quickLookURL != nil {
                            quickLookURL = newID
                        }
                    }
                }
            } else if !store.hasLoaded {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                LibraryEmptyView(
                    hasAnyCaptures: !store.items.isEmpty,
                    hasScreenPermission: hasScreenPermission,
                    isSearching: store.isSearching,
                    selectedFilter: store.selectedFilter,
                    onCaptureArea: captureArea,
                    onOpenScreenPermission: ScreenPermission.openSettings
                )
            }
        }
    }

    private func captureArea() {
        Task { await Screenshot.capture(.area) }
    }

    private func selectItem(_ item: CaptureItem) {
        store.select(item)
        isContentFocused = true
    }

    private func moveSelectionHorizontally(by delta: Int) -> KeyPress.Result {
        store.moveSelectionHorizontally(by: delta)
        return .handled
    }

    private func moveSelectionVertically(byRowDelta rowDelta: Int) -> KeyPress.Result {
        store.moveSelectionVertically(byRowDelta: rowDelta, columns: activeColumnCount)
        return .handled
    }

    private func openSelectedItem() -> KeyPress.Result {
        guard let item = store.selectedItem else { return .ignored }
        store.open(item)
        return .handled
    }

    private func toggleQuickLook() -> KeyPress.Result {
        if quickLookURL != nil {
            quickLookURL = nil
            return .handled
        }
        guard let item = store.selectedItem else { return .ignored }
        quickLookURL = item.url
        return .handled
    }

    private func dismissQuickLook() -> KeyPress.Result {
        guard quickLookURL != nil else { return .ignored }
        quickLookURL = nil
        return .handled
    }

    private func handleCopyKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.subtracting(.capsLock) == .command,
              let item = store.selectedItem else {
            return .ignored
        }
        store.copy(item)
        return .handled
    }
}
