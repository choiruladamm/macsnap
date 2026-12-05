import AppKit
import Foundation
import Observation

/// Holds scanned captures, active sidebar filter, search query, selection, and date-grouped results for the library window.
@Observable
final class LibraryStore {
    private static let reloadCoalesceInterval: Duration = .milliseconds(300)
    private nonisolated static let maxConcurrentBarcodeScans = 4
    private nonisolated static let barcodeFlushBatchSize = 8

    private let tracksActiveSaveFolder: Bool
    private(set) var folderURL: URL
    let thumbnailCache = ThumbnailCache()
    @ObservationIgnored private let barcodeCache = BarcodeCache.shared

    private(set) var items: [CaptureItem] = []
    private(set) var filteredItems: [CaptureItem] = []
    private(set) var filteredURLs: [URL] = []
    private(set) var dateGroups: [CaptureDateGroup] = []
    private(set) var countsByFilter: [LibraryFilter: Int] = [:]
    private(set) var pinnedURLs: Set<URL> = []
    private(set) var hasLoaded = false

    @ObservationIgnored private var activeReloadTask: Task<Void, Never>?
    @ObservationIgnored private var barcodeScanTask: Task<Void, Never>?
    @ObservationIgnored private var barcodeScanKeys: Set<String> = []
    @ObservationIgnored private var lastReloadFinishedAt: ContinuousClock.Instant?

    var selectedItemID: URL?

    var selectedFilter: LibraryFilter = .all {
        didSet {
            if selectedFilter != oldValue {
                updateFilteredItems()
            }
        }
    }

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

    var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(folderURL: URL? = nil) {
        if let folderURL {
            self.tracksActiveSaveFolder = false
            self.folderURL = folderURL
        } else {
            self.tracksActiveSaveFolder = true
            self.folderURL = SaveFolderStore.shared.url
        }
    }

    func isPinned(_ item: CaptureItem) -> Bool {
        pinnedURLs.contains(item.standardizedURL)
    }

    func updatePinnedURLs(_ urls: Set<URL>) {
        guard pinnedURLs != urls else { return }
        pinnedURLs = urls
        updateCounts()
        if selectedFilter == .pinned {
            updateFilteredItems()
        }
    }

    func reload(force: Bool = false) async {
        var didChangeFolder = false
        if tracksActiveSaveFolder {
            SaveFolderStore.shared.refresh(postNotification: true)
            let activeFolder = SaveFolderStore.shared.url
            if activeFolder != folderURL {
                switchFolder(to: activeFolder)
                didChangeFolder = true
            }
        }

        if let activeReloadTask {
            await activeReloadTask.value
            return
        }
        if !force,
           !didChangeFolder,
           let lastReloadFinishedAt,
           lastReloadFinishedAt.duration(to: .now) < Self.reloadCoalesceInterval {
            return
        }

        let folder = folderURL
        let task = Task { @concurrent [weak self] in
            let scanned = await LibraryScanner.scan(folder: folder)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, !Task.isCancelled, self.folderURL == folder else { return }
                self.applyScannedItems(scanned, for: folder)
                self.lastReloadFinishedAt = .now
            }
        }
        activeReloadTask = task
        await task.value
        if activeReloadTask == task {
            activeReloadTask = nil
        }
    }

    func cancelBackgroundWork() {
        barcodeScanTask?.cancel()
        barcodeScanTask = nil
        barcodeScanKeys = []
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

    /// Moves selection up or down by one visual row while respecting date section boundaries.
    func moveSelectionVertically(byRowDelta rowDelta: Int, columns: Int) {
        guard !filteredItems.isEmpty else { return }
        guard let selectedItemID else {
            self.selectedItemID = filteredItems.first?.id
            return
        }

        let columnCount = max(columns, 1)
        let visualRows: [[CaptureItem]] = if columnCount == 1 {
            filteredItems.map { [$0] }
        } else {
            dateGroups.flatMap { group in
                stride(from: 0, to: group.items.count, by: columnCount).map { start in
                    let end = min(start + columnCount, group.items.count)
                    return Array(group.items[start..<end])
                }
            }
        }

        guard let position = findPosition(of: selectedItemID, in: visualRows) else {
            self.selectedItemID = filteredItems.first?.id
            return
        }

        let targetRow = min(max(position.row + rowDelta, 0), visualRows.count - 1)
        let targetCol = min(position.column, visualRows[targetRow].count - 1)
        self.selectedItemID = visualRows[targetRow][targetCol].id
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

    func revealSaveFolder() {
        let target = tracksActiveSaveFolder ? SaveFolder.resolveURL() : folderURL
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    private func switchFolder(to newFolder: URL) {
        folderURL = newFolder
        activeReloadTask?.cancel()
        activeReloadTask = nil
        cancelBackgroundWork()
        thumbnailCache.removeAll()
        selectedItemID = nil
        lastReloadFinishedAt = nil
        // Don't keep showing the previous folder's captures while the new scan runs.
        items = []
        hasLoaded = false
        updateCounts()
        updateFilteredItems()
    }

    private func applyScannedItems(_ scanned: [CaptureItem], for folder: URL) {
        barcodeCache.prune(keeping: Set(scanned.map(\.cacheKey)))

        var enriched: [CaptureItem] = []
        enriched.reserveCapacity(scanned.count)
        var uncached: [CaptureItem] = []

        for item in scanned {
            if let cached = barcodeCache.cachedBarcode(for: item) {
                enriched.append(item.withBarcode(cached))
            } else {
                enriched.append(item)
                uncached.append(item)
            }
        }

        items = enriched
        hasLoaded = true
        updateCounts()
        updateFilteredItems()

        startBarcodeEnrichment(for: uncached, in: folder)
    }

    private func startBarcodeEnrichment(for pendingItems: [CaptureItem], in folder: URL) {
        let pendingKeys = Set(pendingItems.map(\.cacheKey))
        // A reload with the same unscanned files keeps the running scan instead of restarting it.
        if barcodeScanTask != nil, pendingKeys == barcodeScanKeys { return }

        barcodeScanTask?.cancel()
        barcodeScanKeys = pendingKeys
        guard !pendingItems.isEmpty else {
            barcodeScanTask = nil
            return
        }

        barcodeScanTask = Task { @concurrent [weak self] in
            var results: [String: DetectedBarcode?] = [:]

            await withTaskGroup(of: (String, DetectedBarcode?).self) { group in
                var iterator = pendingItems.makeIterator()
                for _ in 0..<Self.maxConcurrentBarcodeScans {
                    guard let item = iterator.next() else { break }
                    group.addTask {
                        let detected = try? await BarcodeReader.detect(inImageAt: item.url)
                        return (item.cacheKey, detected)
                    }
                }

                for await (cacheKey, detected) in group {
                    if Task.isCancelled {
                        group.cancelAll()
                        return
                    }
                    results[cacheKey] = detected
                    // Flush in batches so a later cancel keeps the work already done.
                    if results.count >= Self.barcodeFlushBatchSize {
                        let batch = results
                        results.removeAll(keepingCapacity: true)
                        await MainActor.run {
                            guard let self, self.folderURL == folder else { return }
                            self.applyBarcodeResults(batch)
                        }
                    }
                    if let nextItem = iterator.next() {
                        group.addTask {
                            let detected = try? await BarcodeReader.detect(inImageAt: nextItem.url)
                            return (nextItem.cacheKey, detected)
                        }
                    }
                }
            }

            guard !Task.isCancelled else { return }
            let finalResults = results
            await MainActor.run {
                guard let self, self.folderURL == folder else { return }
                self.applyBarcodeResults(finalResults)
                self.barcodeScanTask = nil
                self.barcodeScanKeys = []
            }
        }
    }

    private func applyBarcodeResults(_ results: [String: DetectedBarcode?]) {
        var didChangeAnyBarcode = false
        var updated = items

        for index in updated.indices {
            let item = updated[index]
            if let detected = results[item.cacheKey] {
                barcodeCache.store(detected, for: item)
                if item.barcode != detected {
                    updated[index] = item.withBarcode(detected)
                    didChangeAnyBarcode = true
                }
            }
        }

        guard didChangeAnyBarcode else { return }
        items = updated
        updateCounts()
        updateFilteredItems()
    }

    private func selectedIndex() -> Int? {
        guard let selectedItemID else { return nil }
        return filteredItems.firstIndex { $0.id == selectedItemID }
    }

    private func findPosition(of id: URL, in rows: [[CaptureItem]]) -> (row: Int, column: Int)? {
        for (rowIndex, row) in rows.enumerated() {
            if let colIndex = row.firstIndex(where: { $0.id == id }) {
                return (rowIndex, colIndex)
            }
        }
        return nil
    }

    private func updateCounts() {
        let now = Date.now
        let calendar = Calendar.current
        var counts: [LibraryFilter: Int] = [:]
        for filter in LibraryFilter.allCases {
            counts[filter] = items.count { filter.matches($0, pinnedURLs: pinnedURLs, now: now, calendar: calendar) }
        }
        countsByFilter = counts
    }

    private func updateFilteredItems() {
        let now = Date.now
        let calendar = Calendar.current
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)

        let filterMatched = items.filter {
            selectedFilter.matches($0, pinnedURLs: pinnedURLs, now: now, calendar: calendar)
        }

        if query.isEmpty {
            filteredItems = filterMatched
        } else {
            filteredItems = filterMatched.filter { $0.matches(query) }
        }

        filteredURLs = filteredItems.map(\.url)
        dateGroups = CaptureDateGroup.group(filteredItems, now: now, calendar: calendar)

        if let selectedItemID, !filteredItems.contains(where: { $0.id == selectedItemID }) {
            self.selectedItemID = nil
        }
    }
}
