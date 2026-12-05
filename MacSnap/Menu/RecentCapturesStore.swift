import AppKit
import Foundation
import Observation

/// Tracks the 5 most recent captures and their menu thumbnails for the menu bar's Recent Captures submenu.
@Observable
final class RecentCapturesStore {
    static let shared = RecentCapturesStore()
    nonisolated static let maxItems = 5

    private static let fallbackThumbnail: NSImage = {
        let image = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
            ?? NSImage(size: NSSize(width: MenuThumbnailRenderer.pointWidth, height: MenuThumbnailRenderer.pointHeight))
        return image
    }()

    private let tracksActiveSaveFolder: Bool
    private var folderURL: URL
    private(set) var entries: [RecentCaptureEntry] = []
    private(set) var referenceDate = Date.now

    @ObservationIgnored private let barcodeCache = BarcodeCache.shared
    @ObservationIgnored private var thumbnailCache: [String: NSImage] = [:]
    @ObservationIgnored private var cachedAppearanceStyle: MenuThumbnailRenderer.AppearanceStyle?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var observerTasks: [Task<Void, Never>] = []

    init(folderURL: URL? = nil) {
        if let folderURL {
            self.tracksActiveSaveFolder = false
            self.folderURL = folderURL
        } else {
            self.tracksActiveSaveFolder = true
            self.folderURL = SaveFolderStore.shared.url
        }
    }

    func startObserving() {
        guard observerTasks.isEmpty else { return }

        observerTasks = [
            Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: Screenshot.didCaptureNotification) {
                    self?.referenceDate = .now
                    self?.scheduleRefresh()
                }
            },
            Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: RecordingCoordinator.didFinishRecordingNotification) {
                    self?.referenceDate = .now
                    self?.scheduleRefresh()
                }
            },
            Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: SaveFolder.didChangeNotification) {
                    self?.referenceDate = .now
                    self?.scheduleRefresh()
                }
            },
            Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: NSMenu.didBeginTrackingNotification) {
                    self?.referenceDate = .now
                    self?.scheduleRefresh()
                }
            },
            Task { [weak self] in
                for await _ in NSWorkspace.shared.notificationCenter.notifications(
                    named: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
                ) {
                    self?.scheduleRefresh()
                }
            },
        ]

        scheduleRefresh()
    }

    func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            await self?.refresh()
        }
    }

    func refresh() async {
        if tracksActiveSaveFolder {
            SaveFolderStore.shared.refresh(postNotification: true)
            let activeFolder = SaveFolderStore.shared.url
            if activeFolder != folderURL {
                folderURL = activeFolder
                thumbnailCache.removeAll()
            }
        }

        let folder = folderURL
        let appearanceStyle = MenuThumbnailRenderer.currentAppearanceStyle()
        let borderColor = MenuThumbnailRenderer.resolvedBorderColor()
        if appearanceStyle != cachedAppearanceStyle {
            thumbnailCache.removeAll()
            cachedAppearanceStyle = appearanceStyle
        }
        let existingThumbnailKeys = Set(thumbnailCache.keys)
        let excludedURLs: Set<URL> = if let activeURL = RecordingCoordinator.shared.activeRecordingURL {
            [activeURL]
        } else {
            []
        }

        let (scanned, newThumbnails) = await Self.scanAndRender(
            folder: folder,
            excludedURLs: excludedURLs,
            existingThumbnailKeys: existingThumbnailKeys,
            borderColor: borderColor,
            increaseContrast: appearanceStyle.increaseContrast
        )
        guard !Task.isCancelled, folder == folderURL else { return }

        let validKeys = Set(scanned.map(\.cacheKey))
        thumbnailCache = thumbnailCache.filter { validKeys.contains($0.key) }

        let thumbnailSize = NSSize(
            width: MenuThumbnailRenderer.pointWidth,
            height: MenuThumbnailRenderer.pointHeight
        )
        for (key, cgImage) in newThumbnails {
            thumbnailCache[key] = NSImage(cgImage: cgImage, size: thumbnailSize)
        }

        var uncachedBarcodes: [CaptureItem] = []
        let initialEntries: [RecentCaptureEntry] = scanned.map { item in
            let enriched: CaptureItem
            if item.isVideo {
                enriched = item
            } else if let cached = barcodeCache.cachedBarcode(for: item) {
                enriched = item.withBarcode(cached)
            } else {
                enriched = item
                uncachedBarcodes.append(item)
            }
            let thumbnail = thumbnailCache[item.cacheKey] ?? Self.fallbackThumbnail
            return RecentCaptureEntry(item: enriched, thumbnail: thumbnail)
        }

        entries = initialEntries
        referenceDate = .now

        guard !uncachedBarcodes.isEmpty else { return }

        let detectedBarcodes = await Self.detectBarcodes(for: uncachedBarcodes)
        guard !Task.isCancelled, folder == folderURL else { return }

        var didChange = false
        var updatedEntries = entries
        for index in updatedEntries.indices {
            let item = updatedEntries[index].item
            if let detected = detectedBarcodes[item.cacheKey] {
                barcodeCache.store(detected, for: item)
                if item.barcode != detected {
                    updatedEntries[index] = RecentCaptureEntry(
                        item: item.withBarcode(detected),
                        thumbnail: updatedEntries[index].thumbnail
                    )
                    didChange = true
                }
            }
        }

        if didChange {
            entries = updatedEntries
        }
    }

    func copy(_ entry: RecentCaptureEntry) {
        Clipboard.copyCaptures(at: [entry.item.url])
    }

    @concurrent
    private static func scanAndRender(
        folder: URL,
        excludedURLs: Set<URL>,
        existingThumbnailKeys: Set<String>,
        borderColor: CGColor,
        increaseContrast: Bool
    ) async -> ([CaptureItem], [String: CGImage]) {
        let scanned = await LibraryScanner.scan(folder: folder, limit: maxItems, excluding: excludedURLs)
        guard !Task.isCancelled else { return ([], [:]) }

        var rendered: [String: CGImage] = [:]
        await withTaskGroup(of: (String, CGImage?).self) { group in
            for item in scanned where !existingThumbnailKeys.contains(item.cacheKey) {
                group.addTask {
                    let image = await MenuThumbnailRenderer.render(
                        url: item.url,
                        borderColor: borderColor,
                        increaseContrast: increaseContrast
                    )
                    return (item.cacheKey, image)
                }
            }
            for await (key, image) in group {
                if let image {
                    rendered[key] = image
                }
            }
        }
        return (scanned, rendered)
    }

    @concurrent
    private static func detectBarcodes(for items: [CaptureItem]) async -> [String: DetectedBarcode?] {
        await withTaskGroup(of: (String, DetectedBarcode?).self) { group in
            for item in items {
                group.addTask {
                    let detected = try? await BarcodeReader.detect(inImageAt: item.url)
                    return (item.cacheKey, detected)
                }
            }
            var results: [String: DetectedBarcode?] = [:]
            for await (key, detected) in group {
                if Task.isCancelled {
                    group.cancelAll()
                    return [:]
                }
                results[key] = detected
            }
            return results
        }
    }
}
