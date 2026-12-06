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

    private struct TrashUndoBatch {
        let id: UUID
        let captures: [TrashedCapture]
    }

    private(set) var items: [CaptureItem] = []
    private(set) var filteredItems: [CaptureItem] = []
    private(set) var filteredURLs: [URL] = []
    private(set) var dateGroups: [CaptureDateGroup] = []
    private(set) var countsByFilter: [LibraryFilter: Int] = [:]
    private(set) var tagCounts: [LibraryTagCount] = []
    private(set) var pinnedURLs: Set<URL> = []
    private(set) var hasLoaded = false
    private(set) var trashUndoCount = 0

    private(set) var activeErrorMessage: String?
    var isErrorPresented = false
    private(set) var renamingItemID: URL?
    var renameDraft = ""
    var isAddingCustomTag = false
    var customTagDraft = ""

    var isRenaming: Bool {
        renamingItemID != nil
    }

    var customTagNames: [String] {
        tagCounts.map(\.name).filter { !FinderTag.standardNameSet.contains($0) }
    }

    @ObservationIgnored private var activeReloadTask: Task<Void, Never>?
    @ObservationIgnored private var pendingFileOperationTask: Task<Void, Never>?
    @ObservationIgnored private var barcodeScanTask: Task<Void, Never>?
    @ObservationIgnored private var barcodeScanKeys: Set<String> = []
    @ObservationIgnored private var lastReloadFinishedAt: ContinuousClock.Instant?
    @ObservationIgnored private var trashUndoStack: [TrashUndoBatch] = []
    @ObservationIgnored private var customTagTargets: [CaptureItem] = []
    @ObservationIgnored private var isUpdatingSelectionInternally = false

    var canUndoTrash: Bool {
        trashUndoCount > 0
    }

    var selectedItemIDs: Set<URL> = [] {
        didSet {
            guard !isUpdatingSelectionInternally else { return }
            syncSelectionAnchors(previous: oldValue)
        }
    }

    /// Most recently focused item within `selectedItemIDs`; drives arrow navigation and Quick Look.
    private(set) var primarySelectedItemID: URL?
    /// Anchor item for Shift-click and Shift-arrow range selection.
    private(set) var selectionAnchorID: URL?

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

    var sortOrder: LibrarySortOrder = .dateNewest {
        didSet {
            if sortOrder != oldValue {
                updateFilteredItems()
            }
        }
    }

    var selectedItems: [CaptureItem] {
        guard !selectedItemIDs.isEmpty else { return [] }
        return filteredItems.filter { selectedItemIDs.contains($0.id) }
    }

    var selectedURLsInDisplayOrder: [URL] {
        selectedItems.map(\.url)
    }

    var primarySelectedItem: CaptureItem? {
        if let primarySelectedItemID,
           let match = filteredItems.first(where: { $0.id == primarySelectedItemID }) {
            return match
        }
        return selectedItems.first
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
        let excludedURLs: Set<URL> = if let activeURL = RecordingCoordinator.shared.activeRecordingURL {
            [activeURL]
        } else {
            []
        }
        let task = Task { @concurrent [weak self] in
            let scanned = await LibraryScanner.scan(folder: folder, excluding: excludedURLs)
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
        setSelection([item.id], primary: item.id, anchor: item.id)
    }

    func selectOnly(id: URL) {
        setSelection([id], primary: id, anchor: id)
    }

    func handleClick(on item: CaptureItem, modifiers: NSEvent.ModifierFlags) {
        let isCommand = modifiers.contains(.command)
        let isShift = modifiers.contains(.shift)

        if isShift {
            let anchorID = selectionAnchorID ?? primarySelectedItemID
            if let anchorID,
               let anchorIndex = filteredItems.firstIndex(where: { $0.id == anchorID }),
               let targetIndex = filteredItems.firstIndex(where: { $0.id == item.id }) {
                let lower = min(anchorIndex, targetIndex)
                let upper = max(anchorIndex, targetIndex)
                let rangeIDs = Set(filteredItems[lower...upper].map(\.id))
                let nextSelection = isCommand ? selectedItemIDs.union(rangeIDs) : rangeIDs
                setSelection(nextSelection, primary: item.id, anchor: anchorID)
                return
            }
            setSelection([item.id], primary: item.id, anchor: item.id)
            return
        }

        if isCommand {
            var nextSelection = selectedItemIDs
            if nextSelection.contains(item.id) {
                nextSelection.remove(item.id)
                let nextPrimary: URL? = if primarySelectedItemID == item.id {
                    filteredItems.first { nextSelection.contains($0.id) }?.id
                } else {
                    primarySelectedItemID
                }
                let nextAnchor: URL? = if selectionAnchorID == item.id {
                    nextPrimary
                } else {
                    selectionAnchorID
                }
                setSelection(nextSelection, primary: nextPrimary, anchor: nextAnchor)
            } else {
                nextSelection.insert(item.id)
                setSelection(nextSelection, primary: item.id, anchor: item.id)
            }
            return
        }

        setSelection([item.id], primary: item.id, anchor: item.id)
    }

    func selectAll() {
        guard !filteredItems.isEmpty else { return }
        let allIDs = Set(filteredItems.map(\.id))
        let primary = primarySelectedItemID.flatMap { allIDs.contains($0) ? $0 : nil } ?? filteredItems.first?.id
        let anchor = selectionAnchorID.flatMap { allIDs.contains($0) ? $0 : nil } ?? primary
        setSelection(allIDs, primary: primary, anchor: anchor)
    }

    func actionTargets(for item: CaptureItem) -> [CaptureItem] {
        if selectedItemIDs.contains(item.id), selectedItemIDs.count > 1 {
            selectedItems
        } else {
            [item]
        }
    }

    func items(for ids: Set<URL>) -> [CaptureItem] {
        guard !ids.isEmpty else { return [] }
        return filteredItems.filter { ids.contains($0.id) }
    }

    func dragURLs(for draggedIDs: [URL]) -> [URL] {
        if draggedIDs.count == 1,
           let id = draggedIDs.first,
           selectedItemIDs.contains(id),
           selectedItemIDs.count > 1 {
            return selectedURLsInDisplayOrder
        }
        let idSet = Set(draggedIDs)
        let ordered = filteredItems.filter { idSet.contains($0.id) }.map(\.url)
        return ordered.isEmpty ? draggedIDs : ordered
    }

    func moveSelectionHorizontally(by delta: Int, extending: Bool = false) {
        guard !filteredItems.isEmpty else { return }
        guard let currentIndex = primarySelectedIndex() else {
            if let first = filteredItems.first {
                select(first)
            }
            return
        }
        let targetIndex = min(max(currentIndex + delta, 0), filteredItems.count - 1)
        let targetID = filteredItems[targetIndex].id
        applyArrowNavigation(to: targetID, extending: extending)
    }

    /// Moves selection up or down by one visual row while respecting date section boundaries.
    func moveSelectionVertically(byRowDelta rowDelta: Int, columns: Int, extending: Bool = false) {
        guard !filteredItems.isEmpty else { return }
        guard let currentID = primarySelectedItem?.id else {
            if let first = filteredItems.first {
                select(first)
            }
            return
        }

        let columnCount = max(columns, 1)
        let visualRows: [[CaptureItem]] = if columnCount == 1 {
            filteredItems.map { [$0] }
        } else if sortOrder.usesDateGroups {
            dateGroups.flatMap { group in
                stride(from: 0, to: group.items.count, by: columnCount).map { start in
                    let end = min(start + columnCount, group.items.count)
                    return Array(group.items[start..<end])
                }
            }
        } else {
            stride(from: 0, to: filteredItems.count, by: columnCount).map { start in
                let end = min(start + columnCount, filteredItems.count)
                return Array(filteredItems[start..<end])
            }
        }

        guard let position = findPosition(of: currentID, in: visualRows) else {
            if let first = filteredItems.first {
                select(first)
            }
            return
        }

        let targetRow = min(max(position.row + rowDelta, 0), visualRows.count - 1)
        let targetCol = min(position.column, visualRows[targetRow].count - 1)
        let targetID = visualRows[targetRow][targetCol].id
        applyArrowNavigation(to: targetID, extending: extending)
    }

    func openInDefaultApp(_ targetItems: [CaptureItem]) {
        openInDefaultApp(targetItems.map(\.url))
    }

    func openInDefaultApp(_ urls: [URL]) {
        for url in urls {
            NSWorkspace.shared.open(url)
        }
    }

    func copy(_ item: CaptureItem) {
        copy([item])
    }

    func copy(_ targetItems: [CaptureItem]) {
        Clipboard.copyCaptures(at: targetItems.map(\.url))
    }

    func pin(_ item: CaptureItem) {
        pin([item])
    }

    func pin(_ targetItems: [CaptureItem]) {
        for item in targetItems where !item.isVideo {
            PinPanel.show(imageAt: item.url)
        }
    }

    func reveal(_ item: CaptureItem) {
        reveal([item])
    }

    func reveal(_ targetItems: [CaptureItem]) {
        let urls = targetItems.map(\.url)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func revealSaveFolder() {
        let target = tracksActiveSaveFolder ? SaveFolder.resolveURL() : folderURL
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    func beginRenaming(_ item: CaptureItem) {
        setSelection([item.id], primary: item.id, anchor: item.id)
        renamingItemID = item.id
        renameDraft = item.fileNameStem
    }

    func cancelRenaming() {
        renamingItemID = nil
        renameDraft = ""
    }

    func commitRename() {
        guard let targetID = renamingItemID,
              let item = items.first(where: { $0.id == targetID }) else {
            cancelRenaming()
            return
        }
        let draft = renameDraft
        renamingItemID = nil
        renameDraft = ""

        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let folder = folderURL
        enqueueFileOperation { [weak self] in
            do {
                let renamed = try await LibraryFileOperations.rename(item, to: draft)
                guard let self, self.folderURL == folder else { return }
                guard renamed.id != item.id else { return }

                self.barcodeCache.migrate(from: item, to: renamed)
                if let index = self.items.firstIndex(where: { $0.id == item.id }) {
                    self.items[index] = renamed
                }
                PinStore.shared.updateImageURL(from: item.url, to: renamed.url)
                NotificationCenter.default.post(
                    name: LibraryFileOperations.didRenameCaptureNotification,
                    object: nil,
                    userInfo: [
                        LibraryFileOperations.oldURLUserInfoKey: item.url,
                        LibraryFileOperations.newURLUserInfoKey: renamed.url,
                    ]
                )

                var nextSelection = self.selectedItemIDs
                if nextSelection.remove(item.id) != nil {
                    nextSelection.insert(renamed.id)
                }
                let nextPrimary = self.primarySelectedItemID == item.id ? renamed.id : self.primarySelectedItemID
                let nextAnchor = self.selectionAnchorID == item.id ? renamed.id : self.selectionAnchorID
                self.setSelection(nextSelection, primary: nextPrimary, anchor: nextAnchor)

                self.updateCounts()
                self.updateFilteredItems()
                self.lastReloadFinishedAt = .now
                RecentCapturesStore.shared.scheduleRefresh()
            } catch {
                guard let self, self.folderURL == folder else { return }
                self.presentError(error.localizedDescription)
            }
        }
    }

    func trash(_ item: CaptureItem, undoManager: UndoManager? = nil) {
        trash([item], undoManager: undoManager)
    }

    func toggleTag(_ tagName: String, for targetItems: [CaptureItem]) {
        guard !targetItems.isEmpty else { return }
        let shouldAdd = !targetItems.allSatisfy { $0.tags.contains(tagName) }
        applyTag(tagName, adding: shouldAdd, to: targetItems)
    }

    func beginAddingCustomTag(for targetItems: [CaptureItem]) {
        guard !targetItems.isEmpty else { return }
        customTagTargets = targetItems
        customTagDraft = ""
        isAddingCustomTag = true
    }

    func commitCustomTag() {
        let targets = customTagTargets
        let draft = customTagDraft
        cancelCustomTag()

        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !targets.isEmpty else { return }
        applyTag(trimmed, adding: true, to: targets)
    }

    func cancelCustomTag() {
        isAddingCustomTag = false
        customTagDraft = ""
        customTagTargets = []
    }

    private func applyTag(_ tagName: String, adding: Bool, to targetItems: [CaptureItem]) {
        let folder = folderURL
        enqueueFileOperation { [weak self] in
            let (updated, errors) = await LibraryFileOperations.applyTag(tagName, adding: adding, to: targetItems)
            guard let self, self.folderURL == folder else { return }

            if !updated.isEmpty {
                let updatedByID = Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0) })
                for index in self.items.indices {
                    if let replacement = updatedByID[self.items[index].id] {
                        self.items[index] = replacement
                    }
                }
                self.updateCounts()
                self.updateFilteredItems()
                self.lastReloadFinishedAt = .now
            }

            if let firstError = errors.first {
                self.presentError(firstError.localizedDescription)
            }
        }
    }

    /// Moves `targetItems` (and any matching `.txt` OCR sidecars) to Trash and registers Undo.
    func trash(_ targetItems: [CaptureItem], undoManager: UndoManager? = nil) {
        guard !targetItems.isEmpty else { return }
        let folder = folderURL
        let nextSelectionID = adjacentSelectionID(afterRemoving: Set(targetItems.map(\.id)))
        // Register synchronously so a redo-time trash lands on the undo stack (and vice versa).
        let batchID = UUID()
        undoManager?.registerUndo(withTarget: self) { target in
            target.restoreTrashBatch(id: batchID, redoItems: targetItems, undoManager: undoManager)
        }
        undoManager?.setActionName("Move to Trash")

        enqueueFileOperation { [weak self] in
            let (trashed, errors) = await LibraryFileOperations.trash(targetItems)
            guard let self, self.folderURL == folder else { return }

            if !trashed.isEmpty {
                let trashedIDs = Set(trashed.map(\.item.id))
                let trashedStandardizedURLs = Set(trashed.map(\.item.standardizedURL))

                PinStore.shared.closePanels(for: trashedStandardizedURLs)
                NotificationCenter.default.post(
                    name: LibraryFileOperations.didTrashCapturesNotification,
                    object: nil,
                    userInfo: [
                        LibraryFileOperations.trashedURLsUserInfoKey: Array(trashedStandardizedURLs),
                    ]
                )
                self.items.removeAll { trashedIDs.contains($0.id) }
                self.updateCounts()
                self.updateFilteredItems()

                if self.selectedItemIDs.isEmpty,
                   let nextSelectionID,
                   self.filteredItems.contains(where: { $0.id == nextSelectionID }) {
                    self.setSelection([nextSelectionID], primary: nextSelectionID, anchor: nextSelectionID)
                }

                self.trashUndoStack.append(TrashUndoBatch(id: batchID, captures: trashed))
                self.trashUndoCount = self.trashUndoStack.count

                self.lastReloadFinishedAt = .now
                RecentCapturesStore.shared.scheduleRefresh()
            }

            if let firstError = errors.first {
                self.presentError(firstError.localizedDescription)
            }
        }
    }

    func undoLastTrash(undoManager: UndoManager? = nil) {
        guard let latest = trashUndoStack.last else { return }
        restoreTrashBatch(id: latest.id, redoItems: latest.captures.map(\.item), undoManager: undoManager)
    }

    func clearUndoHistory(undoManager: UndoManager? = nil) {
        trashUndoStack.removeAll()
        trashUndoCount = 0
        undoManager?.removeAllActions(withTarget: self)
    }

    func dismissError() {
        isErrorPresented = false
        activeErrorMessage = nil
    }

    func presentError(_ message: String) {
        activeErrorMessage = message
        isErrorPresented = true
    }

    private func restoreTrashBatch(id batchID: UUID, redoItems: [CaptureItem], undoManager: UndoManager?) {
        undoManager?.registerUndo(withTarget: self) { target in
            target.trash(redoItems, undoManager: undoManager)
        }
        undoManager?.setActionName("Move to Trash")
        let folder = folderURL

        enqueueFileOperation { [weak self] in
            // Look the batch up after the queued trash finishes, so a fast ⌘Z doesn't miss it.
            guard let self, let index = self.trashUndoStack.lastIndex(where: { $0.id == batchID }) else { return }
            let batch = self.trashUndoStack.remove(at: index)
            self.trashUndoCount = self.trashUndoStack.count
            let (restored, errors) = await LibraryFileOperations.restore(batch.captures)
            guard self.folderURL == folder else { return }

            if !restored.isEmpty {
                let existingIDs = Set(self.items.map(\.id))
                let restoredItems = restored.map(\.item).filter { !existingIDs.contains($0.id) }
                self.items.append(contentsOf: restoredItems)
                self.items.sort { lhs, rhs in
                    if lhs.displayDate != rhs.displayDate {
                        lhs.displayDate > rhs.displayDate
                    } else {
                        lhs.fileName > rhs.fileName
                    }
                }
                self.updateCounts()
                self.updateFilteredItems()

                let restoredVisibleIDs = Set(
                    restored.map(\.item.id).filter { id in
                        self.filteredItems.contains { $0.id == id }
                    }
                )
                if !restoredVisibleIDs.isEmpty {
                    let firstVisible = self.filteredItems.first { restoredVisibleIDs.contains($0.id) }?.id
                    self.setSelection(restoredVisibleIDs, primary: firstVisible, anchor: firstVisible)
                }

                self.lastReloadFinishedAt = .now
                RecentCapturesStore.shared.scheduleRefresh()
            }

            if let firstError = errors.first {
                self.presentError(firstError.localizedDescription)
            }
        }
    }

    private func enqueueFileOperation(_ operation: @escaping @MainActor () async -> Void) {
        let previous = pendingFileOperationTask
        let task = Task {
            await previous?.value
            await operation()
        }
        pendingFileOperationTask = task
    }

    private func adjacentSelectionID(afterRemoving removedIDs: Set<URL>) -> URL? {
        guard let firstRemovedIndex = filteredItems.firstIndex(where: { removedIDs.contains($0.id) }) else {
            return primarySelectedItemID
        }
        if let nextItem = filteredItems[firstRemovedIndex...].first(where: { !removedIDs.contains($0.id) }) {
            return nextItem.id
        }
        return filteredItems[..<firstRemovedIndex].last(where: { !removedIDs.contains($0.id) })?.id
    }

    private func switchFolder(to newFolder: URL) {
        folderURL = newFolder
        activeReloadTask?.cancel()
        activeReloadTask = nil
        cancelBackgroundWork()
        thumbnailCache.removeAll()
        cancelRenaming()
        cancelCustomTag()
        setSelection([], primary: nil, anchor: nil)
        trashUndoStack.removeAll()
        trashUndoCount = 0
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
            if item.isVideo {
                enriched.append(item)
            } else if let cached = barcodeCache.cachedBarcode(for: item) {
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

    private func primarySelectedIndex() -> Int? {
        guard let primaryID = primarySelectedItem?.id else { return nil }
        return filteredItems.firstIndex { $0.id == primaryID }
    }

    private func applyArrowNavigation(to targetID: URL, extending: Bool) {
        if extending,
           let anchorID = selectionAnchorID ?? primarySelectedItemID,
           let anchorIndex = filteredItems.firstIndex(where: { $0.id == anchorID }),
           let targetIndex = filteredItems.firstIndex(where: { $0.id == targetID }) {
            let lower = min(anchorIndex, targetIndex)
            let upper = max(anchorIndex, targetIndex)
            let rangeIDs = Set(filteredItems[lower...upper].map(\.id))
            setSelection(rangeIDs, primary: targetID, anchor: anchorID)
        } else {
            setSelection([targetID], primary: targetID, anchor: targetID)
        }
    }

    private func setSelection(_ ids: Set<URL>, primary: URL?, anchor: URL?) {
        isUpdatingSelectionInternally = true
        selectedItemIDs = ids
        primarySelectedItemID = primary
        selectionAnchorID = anchor
        isUpdatingSelectionInternally = false
    }

    private func syncSelectionAnchors(previous: Set<URL>) {
        guard !selectedItemIDs.isEmpty else {
            primarySelectedItemID = nil
            selectionAnchorID = nil
            return
        }
        let added = selectedItemIDs.subtracting(previous)
        if let newest = filteredItems.first(where: { added.contains($0.id) })?.id {
            primarySelectedItemID = newest
            let anchorStillSelected = selectionAnchorID.map { selectedItemIDs.contains($0) } ?? false
            if !anchorStillSelected {
                selectionAnchorID = newest
            }
        } else if let current = primarySelectedItemID, !selectedItemIDs.contains(current) {
            primarySelectedItemID = filteredItems.first { selectedItemIDs.contains($0.id) }?.id
        } else if primarySelectedItemID == nil {
            primarySelectedItemID = filteredItems.first { selectedItemIDs.contains($0.id) }?.id
        }
        if let anchor = selectionAnchorID, !selectedItemIDs.contains(anchor) {
            selectionAnchorID = primarySelectedItemID
        } else if selectionAnchorID == nil {
            selectionAnchorID = primarySelectedItemID
        }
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
        for filter in LibraryFilter.builtInFilters {
            counts[filter] = items.count { filter.matches($0, pinnedURLs: pinnedURLs, now: now, calendar: calendar) }
        }
        countsByFilter = counts

        var rawTagCounts: [String: Int] = [:]
        for item in items {
            for tag in Set(item.tags) {
                rawTagCounts[tag, default: 0] += 1
            }
        }
        tagCounts = rawTagCounts
            .map { LibraryTagCount(name: $0.key, count: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func updateFilteredItems() {
        let now = Date.now
        let calendar = Calendar.current
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)

        let filterMatched = items.filter {
            selectedFilter.matches($0, pinnedURLs: pinnedURLs, now: now, calendar: calendar)
        }

        let matched: [CaptureItem] = if query.isEmpty {
            filterMatched
        } else {
            filterMatched.filter { $0.matches(query) }
        }

        filteredItems = sortOrder.sort(matched)
        filteredURLs = filteredItems.map(\.url)
        dateGroups = sortOrder.usesDateGroups
            ? CaptureDateGroup.group(filteredItems, now: now, calendar: calendar)
            : []

        let visibleIDs = Set(filteredURLs)
        if let renamingItemID, !visibleIDs.contains(renamingItemID) {
            cancelRenaming()
        }
        let retainedIDs = selectedItemIDs.intersection(visibleIDs)
        if retainedIDs != selectedItemIDs {
            let nextPrimary = primarySelectedItemID.flatMap { retainedIDs.contains($0) ? $0 : nil }
                ?? filteredItems.first { retainedIDs.contains($0.id) }?.id
            let nextAnchor = selectionAnchorID.flatMap { retainedIDs.contains($0) ? $0 : nil } ?? nextPrimary
            setSelection(retainedIDs, primary: nextPrimary, anchor: nextAnchor)
        }
    }
}
