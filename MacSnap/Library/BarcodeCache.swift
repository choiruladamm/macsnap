import Foundation

/// Caches Vision barcode detection results in memory keyed by `CaptureItem.cacheKey`.
final class BarcodeCache {
    private var entries: [String: DetectedBarcode?] = [:]

    func cachedBarcode(for item: CaptureItem) -> DetectedBarcode?? {
        entries[item.cacheKey]
    }

    func store(_ barcode: DetectedBarcode?, for item: CaptureItem) {
        entries[item.cacheKey] = barcode
    }

    func prune(keeping validKeys: Set<String>) {
        entries = entries.filter { validKeys.contains($0.key) }
    }
}
