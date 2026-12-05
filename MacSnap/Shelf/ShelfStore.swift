import AppKit
import Foundation
import Observation

/// Holds session file references for the floating drag-and-drop shelf without copying or moving user files.
@Observable
final class ShelfStore {
    static let shared = ShelfStore()

    private(set) var items: [ShelfItem] = []
    var isVisible = false
    var dockedEdge: ShelfEdge {
        didSet {
            guard oldValue != dockedEdge, let defaults = edgeDefaults else { return }
            defaults.set(dockedEdge.rawValue, forKey: ShelfLayout.edgeStorageKey)
        }
    }

    let thumbnailCache = ShelfThumbnailCache()

    private let fileExists: (String) -> Bool
    private let makeItem: (URL) -> ShelfItem
    private let edgeDefaults: UserDefaults?

    init(
        fileExists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        makeItem: @escaping (URL) -> ShelfItem = { ShelfItem.make(from: $0) },
        edgeDefaults: UserDefaults? = .standard
    ) {
        self.fileExists = fileExists
        self.makeItem = makeItem
        self.edgeDefaults = edgeDefaults
        if let raw = edgeDefaults?.string(forKey: ShelfLayout.edgeStorageKey),
           let savedEdge = ShelfEdge(rawValue: raw) {
            self.dockedEdge = savedEdge
        } else {
            self.dockedEdge = .trailing
        }
    }

    var count: Int {
        items.count
    }

    var isEmpty: Bool {
        items.isEmpty
    }

    var existingItems: [ShelfItem] {
        items.filter { !$0.isMissing }
    }

    var existingURLs: [URL] {
        existingItems.map(\.url)
    }

    var missingCount: Int {
        items.count { $0.isMissing }
    }

    /// Adds references to existing local file URLs, deduplicating against held items and within `urls`.
    /// Returns the number of newly added items.
    @discardableResult
    func add(urls: [URL]) -> Int {
        var existingIDs = Set(items.map(\.id))
        var addedCount = 0

        for url in urls {
            guard url.isFileURL else { continue }
            let standardized = url.standardizedFileURL
            guard fileExists(standardized.path) else { continue }

            if existingIDs.contains(standardized) {
                // If an item was previously marked missing and has reappeared on disk, restore it.
                if let index = items.firstIndex(where: { $0.id == standardized && $0.isMissing }) {
                    items[index] = makeItem(standardized)
                }
                continue
            }

            existingIDs.insert(standardized)
            items.append(makeItem(standardized))
            addedCount += 1
        }

        return addedCount
    }

    /// Decodes dropped `NSItemProvider`s into file URLs and adds them to the shelf.
    @discardableResult
    func add(from providers: [NSItemProvider]) async -> Int {
        let urls = await ShelfDropDecoder.extractFileURLs(from: providers)
        return add(urls: urls)
    }

    func remove(_ item: ShelfItem) {
        remove(id: item.id)
    }

    func remove(id: URL) {
        let standardized = id.standardizedFileURL
        items.removeAll { $0.id == standardized }
    }

    /// Checks file existence and drops any entries whose backing files were moved or deleted.
    @discardableResult
    func removeMissing() -> Int {
        refreshAvailability()
        let before = items.count
        items.removeAll(where: \.isMissing)
        return before - items.count
    }

    func clear() {
        items.removeAll()
        thumbnailCache.removeAll()
    }

    /// Refreshes `isMissing` for each held reference against the filesystem.
    func refreshAvailability() {
        for index in items.indices {
            let missing = !fileExists(items[index].url.path)
            if items[index].isMissing != missing {
                items[index].isMissing = missing
            }
        }
    }

    /// Returns a file-URL `NSItemProvider` for `item` if the file still exists on disk.
    func itemProvider(for item: ShelfItem) -> NSItemProvider? {
        guard fileExists(item.url.path) else {
            markMissing(id: item.id)
            return nil
        }
        let provider = NSItemProvider(object: item.url as NSURL)
        provider.suggestedName = item.fileName
        return provider
    }

    /// Returns file-URL `NSItemProvider`s for every currently existing file in `targetItems`.
    func itemProviders(for targetItems: [ShelfItem]) -> [NSItemProvider] {
        refreshAvailability()
        return targetItems.compactMap { item -> NSItemProvider? in
            guard fileExists(item.url.path) else { return nil }
            let provider = NSItemProvider(object: item.url as NSURL)
            provider.suggestedName = item.fileName
            return provider
        }
    }

    /// Returns file-URL `NSItemProvider`s for all currently existing items held on the shelf.
    func allItemProviders() -> [NSItemProvider] {
        itemProviders(for: items)
    }

    /// Validates file existence and returns the file URLs eligible to drag out.
    func validDragURLs(for targetItems: [ShelfItem]) -> [URL] {
        refreshAvailability()
        return targetItems.compactMap { item in
            fileExists(item.url.path) ? item.url : nil
        }
    }

    func revealInFinder(_ item: ShelfItem) {
        guard fileExists(item.url.path) else {
            markMissing(id: item.id)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func open(_ item: ShelfItem) {
        guard fileExists(item.url.path) else {
            markMissing(id: item.id)
            return
        }
        NSWorkspace.shared.open(item.url)
    }

    func copyFileReference(_ item: ShelfItem) {
        guard fileExists(item.url.path) else {
            markMissing(id: item.id)
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([item.url as NSURL])
    }

    func toggleEdge() {
        dockedEdge = dockedEdge.opposite
    }

    private func markMissing(id: URL) {
        if let index = items.firstIndex(where: { $0.id == id }), !items[index].isMissing {
            items[index].isMissing = true
        }
    }
}
