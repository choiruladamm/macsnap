import AppKit
import Foundation
import Observation

/// Holds the scanned captures, search query, selection, and filtered results for the library window.
@Observable
final class LibraryStore {
    private static let reloadCoalesceInterval: Duration = .milliseconds(300)

    private let folderURL: URL
    let thumbnailCache = ThumbnailCache()

    private(set) var items: [CaptureItem] = []
    private(set) var filteredItems: [CaptureItem] = []
    private(set) var filteredURLs: [URL] = []
    private(set) var hasLoaded = false

    @ObservationIgnored private var activeReloadTask: Task<Void, Never>?
    @ObservationIgnored private var lastReloadFinishedAt: ContinuousClock.Instant?

    var selectedItemID: URL?

    var searchText = "" {
        didSet {
            if searchText != oldValue {
                updateFilteredItems()
            }
        }
    }

    var selectedItem: CaptureItem? {
        guard let selectedItemID else { return nil }
        return filteredItems.first { $0.id == selectedItemID }
    }

    init(folderURL: URL = SaveFolder.url) {
        self.folderURL = folderURL
    }

    func reload() async {
        if let activeReloadTask {
            await activeReloadTask.value
            return
        }
        if let lastReloadFinishedAt,
           lastReloadFinishedAt.duration(to: .now) < Self.reloadCoalesceInterval {
            return
        }

        let folder = folderURL
        let task = Task { @concurrent [weak self] in
            let scanned = await LibraryScanner.scan(folder: folder)
            await MainActor.run {
                guard let self else { return }
                self.items = scanned
                self.hasLoaded = true
                self.updateFilteredItems()
                self.lastReloadFinishedAt = .now
            }
        }
        activeReloadTask = task
        defer { activeReloadTask = nil }
        await task.value
    }

    func select(_ item: CaptureItem) {
        selectedItemID = item.id
    }

    func moveSelectionHorizontally(by delta: Int) {
        guard !filteredItems.isEmpty else { return }
        guard let currentIndex = selectedIndex() else {
            selectedItemID = filteredItems.first?.id
            return
        }
        let targetIndex = min(max(currentIndex + delta, 0), filteredItems.count - 1)
        selectedItemID = filteredItems[targetIndex].id
    }

    func moveSelectionVertically(byRowDelta rowDelta: Int, columns: Int) {
        guard !filteredItems.isEmpty else { return }
        guard let currentIndex = selectedIndex() else {
            selectedItemID = filteredItems.first?.id
            return
        }
        let columnCount = max(columns, 1)
        let currentRow = currentIndex / columnCount
        let lastRow = (filteredItems.count - 1) / columnCount

        let targetIndex: Int = if rowDelta > 0 {
            if currentRow < lastRow {
                min(currentIndex + columnCount, filteredItems.count - 1)
            } else {
                currentIndex
            }
        } else if rowDelta < 0 {
            if currentRow > 0 {
                max(currentIndex - columnCount, 0)
            } else {
                currentIndex
            }
        } else {
            currentIndex
        }
        selectedItemID = filteredItems[targetIndex].id
    }

    func open(_ item: CaptureItem) {
        NSWorkspace.shared.open(item.url)
    }

    func copy(_ item: CaptureItem) {
        Clipboard.copyPNG(at: item.url)
    }

    func pin(_ item: CaptureItem) {
        PinPanel.show(imageAt: item.url)
    }

    func reveal(_ item: CaptureItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    private func selectedIndex() -> Int? {
        guard let selectedItemID else { return nil }
        return filteredItems.firstIndex { $0.id == selectedItemID }
    }

    private func updateFilteredItems() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            filteredItems = items
        } else {
            filteredItems = items.filter { $0.matches(query) }
        }
        filteredURLs = filteredItems.map(\.url)
        if let selectedItemID, !filteredItems.contains(where: { $0.id == selectedItemID }) {
            self.selectedItemID = nil
        }
    }
}
