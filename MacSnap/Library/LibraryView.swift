import KeyboardShortcuts
import QuickLook
import SwiftUI

/// Main Library window combining a floating filter sidebar, toolbar controls, search, and capture views.
struct LibraryView: View {
    let pinStore: PinStore
    let saveFolder: SaveFolderStore

    @State private var store = LibraryStore()
    @State private var quickLookURL: URL?
    @State private var hasScreenPermission = ScreenPermission.isGranted
    @Environment(\.undoManager) private var undoManager
    @Environment(\.openWindow) private var openWindow
    @AppStorage(LibraryLayout.layoutModeStorageKey) private var layoutMode = LibraryLayoutMode.grid
    @AppStorage(LibraryLayout.thumbnailSizeStorageKey) private var thumbnailSize = LibraryLayout.defaultThumbnailSize
    @AppStorage(LibraryLayout.sortOrderStorageKey) private var sortOrder = LibrarySortOrder.dateNewest

    init(pinStore: PinStore = .shared, saveFolder: SaveFolderStore = .shared) {
        self.pinStore = pinStore
        self.saveFolder = saveFolder
    }

    var body: some View {
        NavigationSplitView {
            LibrarySidebarView(
                selectedFilter: $store.selectedFilter,
                countsByFilter: store.countsByFilter,
                tagCounts: store.tagCounts,
                saveFolderDisplayPath: saveFolder.displayPath,
                onRevealSaveFolder: store.revealSaveFolder
            )
        } detail: {
            LibraryContentView(
                store: store,
                layoutMode: layoutMode,
                thumbnailSize: clampedThumbnailSize,
                hasScreenPermission: hasScreenPermission,
                captureAreaShortcutDescription: KeyboardShortcuts.getShortcut(for: .captureArea)?.description,
                quickLookURL: $quickLookURL,
                onEditRecordingURL: editRecording(at:)
            )
            .navigationTitle(store.selectedFilter.title)
            .navigationSubtitle(subtitleText)
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    Menu {
                        Picker("Sort By", selection: $sortOrder) {
                            ForEach(LibrarySortOrder.allCases) { order in
                                Text(order.title).tag(order)
                            }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Label("Sort", systemImage: "arrow.up.arrow.down")
                    }
                    .help("Sort captures (\(sortOrder.title))")
                }

                ToolbarItem(placement: .automatic) {
                    Picker("View Mode", selection: $layoutMode) {
                        ForEach(LibraryLayoutMode.allCases) { mode in
                            Label(mode.title, systemImage: mode.systemImage)
                                .tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .help("Switch between Grid and List view")
                }

                ToolbarItem(placement: .automatic) {
                    HStack(spacing: 6) {
                        Image(systemName: "photo")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)

                        Slider(
                            value: $thumbnailSize,
                            in: LibraryLayout.minThumbnailSize...LibraryLayout.maxThumbnailSize
                        ) {
                            Text("Thumbnail Size")
                        }
                        .labelsHidden()
                        .controlSize(.mini)
                        .frame(width: 84)
                    }
                    .padding(.horizontal, 6)
                    .help(layoutMode == .grid ? "Adjust thumbnail size" : "Thumbnail size applies to Grid view")
                    // Dimmed rather than removed in list mode, so the View Mode picker doesn't shift under the cursor
                    // and the toolbar doesn't show an empty capsule.
                    .disabled(layoutMode != .grid)
                }
            }
        }
        .frame(minWidth: LibraryLayout.minWindowWidth, minHeight: LibraryLayout.minWindowHeight)
        .searchable(text: $store.searchText, prompt: "Search captures")
        .quickLookPreview($quickLookURL, in: store.filteredURLs)
        .task {
            RecordingEditorCoordinator.shared.registerWindowOpener {
                openWindow(id: RecordingEditorWindow.id)
            }
            hasScreenPermission = ScreenPermission.isGranted
            await store.reload()
        }
        .task {
            await observeAppActivation()
        }
        .task {
            await observeFinishedRecordings()
        }
        .task {
            await observeScreenshots()
        }
        .task(id: store.folderURL) {
            await observeFolderChanges(in: store.folderURL)
        }
        .onChange(of: sortOrder, initial: true) { _, newOrder in
            store.sortOrder = newOrder
        }
        .onChange(of: pinStore.pinnedURLs, initial: true) { _, newURLs in
            store.updatePinnedURLs(newURLs)
        }
        .onChange(of: saveFolder.url) { _, _ in
            Task { await store.reload(force: true) }
        }
        .onChange(of: quickLookURL) { _, newURL in
            if let newURL, store.primarySelectedItemID != newURL {
                store.selectOnly(id: newURL)
            }
        }
        .onChange(of: store.filteredURLs) { _, urls in
            if let current = quickLookURL, !urls.contains(current) {
                quickLookURL = nil
            }
        }
        .onDisappear {
            store.cancelBackgroundWork()
            store.clearUndoHistory(undoManager: undoManager)
        }
        .alert("Couldn’t Complete Action", isPresented: $store.isErrorPresented) {
            Button("OK", role: .cancel) {
                store.dismissError()
            }
        } message: {
            Text(store.activeErrorMessage ?? "")
        }
        .alert("New Tag", isPresented: $store.isAddingCustomTag) {
            TextField("Tag Name", text: $store.customTagDraft)
            Button("Add") {
                store.commitCustomTag()
            }
            Button("Cancel", role: .cancel) {
                store.cancelCustomTag()
            }
        } message: {
            Text("Enter a Finder tag name to apply to the selected capture.")
        }
    }

    private var subtitleText: Text {
        let total = store.filteredItems.count
        let selected = store.selectedItemIDs.count
        if selected > 1 {
            return Text("^[\(total) item](inflect: true) · \(selected) selected")
        }
        return Text("^[\(total) item](inflect: true)")
    }

    private var clampedThumbnailSize: Double {
        min(max(thumbnailSize, LibraryLayout.minThumbnailSize), LibraryLayout.maxThumbnailSize)
    }

    private func observeAppActivation() async {
        for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
            hasScreenPermission = ScreenPermission.isGranted
            await store.reload()
        }
    }

    private func observeFinishedRecordings() async {
        for await _ in NotificationCenter.default.notifications(named: RecordingCoordinator.didFinishRecordingNotification) {
            await store.reload(force: true)
        }
    }

    /// Screenshots land in the save folder too, but the capture notification arrives once the PNG is
    /// complete, so it refreshes without waiting on the folder watcher's debounce.
    private func observeScreenshots() async {
        for await _ in NotificationCenter.default.notifications(named: Screenshot.didCaptureNotification) {
            await store.reload(force: true)
        }
    }

    /// Picks up files other paths write into the folder (editor and post-stop exports, scroll captures).
    /// Runs only while this view is on screen and restarts when the save folder changes.
    private func observeFolderChanges(in folder: URL) async {
        for await _ in LibraryFolderWatcher.changes(in: folder) {
            await store.reload(force: true)
        }
    }

    private func editRecording(at url: URL) {
        RecordingEditorCoordinator.shared.registerWindowOpener {
            openWindow(id: RecordingEditorWindow.id)
        }
        RecordingEditorCoordinator.shared.open(masterVideoURL: url)
    }
}
