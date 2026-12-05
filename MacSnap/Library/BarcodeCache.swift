import Foundation

/// Caches Vision barcode detection results in memory keyed by `CaptureItem.cacheKey`.
/// Shared for the app's lifetime so reopening the Library window does not rescan every capture.
final class BarcodeCache {
    static let shared = BarcodeCache()

    private var entries: [String: DetectedBarcode?] = [:]

    func cachedBarcode(for item: CaptureItem) -> DetectedBarcode?? {
        entries[item.cacheKey]
    }

    func store(_ barcode: DetectedBarcode?, for item: CaptureItem) {
        entries[item.cacheKey] = barcode
    }

    func migrate(from oldItem: CaptureItem, to newItem: CaptureItem) {
        if let existing = entries.removeValue(forKey: oldItem.cacheKey) {
            entries[newItem.cacheKey] = existing
        }
    }

    func prune(keeping validKeys: Set<String>) {
        entries = entries.filter { validKeys.contains($0.key) }
    }
}
