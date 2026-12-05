import Foundation
import Observation

/// Holds the scanned captures, search query, and filtered results for the library window.
@Observable
final class LibraryStore {
    private let folderURL: URL
    let thumbnailCache = ThumbnailCache()

    private(set) var items: [CaptureItem] = []
    private(set) var filteredItems: [CaptureItem] = []
    private(set) var hasLoaded = false

    var searchText = "" {
        didSet {
            if searchText != oldValue {
                updateFilteredItems()
            }
        }
    }

    init(folderURL: URL = SaveFolder.url) {
        self.folderURL = folderURL
    }

    func reload() async {
        let scanned = await LibraryScanner.scan(folder: folderURL)
        guard !Task.isCancelled else { return }
        items = scanned
        hasLoaded = true
        updateFilteredItems()
    }

    private func updateFilteredItems() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            filteredItems = items
        } else {
            filteredItems = items.filter { $0.matches(query) }
        }
    }
}
