import AppKit
import CoreGraphics
import Foundation
import QuickLookThumbnailing

/// Generates QuickLook thumbnails off the main actor with `NSWorkspace` file-icon fallback, cached in memory.
final class ShelfThumbnailCache {
    private let cache: NSCache<NSString, NSImage>

    init(countLimit: Int = 100) {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = countLimit
        self.cache = cache
    }

    func cachedImage(for item: ShelfItem) -> NSImage? {
        cache.object(forKey: item.cacheKey as NSString)
    }

    func removeAll() {
        cache.removeAllObjects()
    }

    /// Returns a cached or newly rendered QuickLook thumbnail, falling back to the file's system icon.
    func thumbnail(for item: ShelfItem, scale: Double = 2.0) async -> NSImage {
        let key = item.cacheKey as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }

        let fallbackIcon = NSWorkspace.shared.icon(forFile: item.url.path)
        guard !item.isMissing, !item.isDirectory else {
            if !item.isMissing {
                cache.setObject(fallbackIcon, forKey: key)
            }
            return fallbackIcon
        }

        let targetScale = max(1.0, scale)
        if let cgImage = await Self.generateQuickLookCGImage(
            for: item.url,
            pointSize: ShelfLayout.thumbnailPixelSize,
            scale: targetScale
        ) {
            guard !Task.isCancelled else { return fallbackIcon }
            let image = NSImage(
                cgImage: cgImage,
                size: NSSize(width: cgImage.width, height: cgImage.height)
            )
            cache.setObject(image, forKey: key)
            return image
        }

        cache.setObject(fallbackIcon, forKey: key)
        return fallbackIcon
    }

    /// Synchronous icon fallback used when building AppKit drag-preview images immediately on mouse drag.
    func dragImage(for item: ShelfItem) -> NSImage {
        if let cached = cachedImage(for: item) {
            return cached
        }
        return NSWorkspace.shared.icon(forFile: item.url.path)
    }

    @concurrent
    private static func generateQuickLookCGImage(
        for url: URL,
        pointSize: Double,
        scale: Double
    ) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: pointSize, height: pointSize),
            scale: CGFloat(scale),
            representationTypes: .thumbnail
        )
        let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
        guard !Task.isCancelled else { return nil }
        return representation?.cgImage
    }
}
