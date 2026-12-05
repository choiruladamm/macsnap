import QuickLook
import SwiftUI

struct LibraryView: View {
    private nonisolated static let minColumnWidth = 180.0
    private static let maxColumnWidth = 240.0
    private nonisolated static let gridSpacing = 16.0
    private static let gridPadding = 16.0
    private static let columns = [
        GridItem(.adaptive(minimum: minColumnWidth, maximum: maxColumnWidth), spacing: gridSpacing),
    ]

    @State private var store = LibraryStore()
    @State private var columnCount = 1
    @State private var quickLookURL: URL?
    @FocusState private var isGridFocused: Bool

    var body: some View {
        ZStack {
            if !store.filteredItems.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: Self.columns, spacing: Self.gridSpacing) {
                            ForEach(store.filteredItems) { item in
                                LibraryGridItem(
                                    item: item,
                                    isSelected: store.selectedItemID == item.id,
                                    thumbnailCache: store.thumbnailCache,
                                    onSelect: { selectItem(item) },
                                    onOpen: { store.open(item) },
                                    onCopy: { store.copy(item) },
                                    onPin: { store.pin(item) },
                                    onReveal: { store.reveal(item) }
                                )
                            }
                        }
                        .onGeometryChange(for: Int.self) { geometry in
                            Self.columnCount(forWidth: geometry.size.width)
                        } action: { newCount in
                            columnCount = newCount
                        }
                        .padding(Self.gridPadding)
                    }
                    .focusable()
                    .focused($isGridFocused)
                    .focusEffectDisabled()
                    .onAppear {
                        // The grid is rebuilt when results return mid-search; don't steal focus from the field.
                        if store.searchText.isEmpty {
                            isGridFocused = true
                        }
                    }
                    .onKeyPress(.leftArrow) { moveSelectionHorizontally(by: -1) }
                    .onKeyPress(.rightArrow) { moveSelectionHorizontally(by: 1) }
                    .onKeyPress(.upArrow) { moveSelectionVertically(byRowDelta: -1) }
                    .onKeyPress(.downArrow) { moveSelectionVertically(byRowDelta: 1) }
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
            } else if store.items.isEmpty {
                ContentUnavailableView(
                    "No Captures Yet",
                    systemImage: "photo.on.rectangle.angled",
                    description: Text("Screenshots you take will appear here.")
                )
            } else {
                ContentUnavailableView.search(text: store.searchText)
            }
        }
        .frame(minWidth: 480, minHeight: 360)
        .task {
            await store.reload()
        }
        .task {
            await observeAppActivation()
        }
        .searchable(text: $store.searchText, prompt: "Search captures and text")
        .quickLookPreview($quickLookURL, in: store.filteredURLs)
        .onChange(of: quickLookURL) { _, newURL in
            if let newURL, store.selectedItemID != newURL {
                store.selectedItemID = newURL
            }
        }
        .onChange(of: store.filteredURLs) { _, urls in
            if let current = quickLookURL, !urls.contains(current) {
                quickLookURL = nil
            }
        }
    }

    private func observeAppActivation() async {
        for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
            await store.reload()
        }
    }

    private func selectItem(_ item: CaptureItem) {
        store.select(item)
        isGridFocused = true
    }

    private func moveSelectionHorizontally(by delta: Int) -> KeyPress.Result {
        store.moveSelectionHorizontally(by: delta)
        return .handled
    }

    private func moveSelectionVertically(byRowDelta rowDelta: Int) -> KeyPress.Result {
        store.moveSelectionVertically(byRowDelta: rowDelta, columns: columnCount)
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

    private nonisolated static func columnCount(forWidth width: Double) -> Int {
        guard width > 0 else { return 1 }
        return max(1, Int((width + gridSpacing) / (minColumnWidth + gridSpacing)))
    }
}
