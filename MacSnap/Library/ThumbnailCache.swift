import CoreGraphics
import Foundation
import ImageIO

/// Generates downsampled ImageIO thumbnails off the main actor and caches them in memory.
final class ThumbnailCache {
    private static let thumbnailMaxPixelSize = 480

    private let cache: NSCache<NSString, CGImage>

    init(countLimit: Int = 200) {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = countLimit
        self.cache = cache
    }

    func cachedImage(for item: CaptureItem) -> CGImage? {
        cache.object(forKey: item.cacheKey as NSString)
    }

    func removeAll() {
        cache.removeAllObjects()
    }

    func image(for item: CaptureItem) async -> CGImage? {
        let key = item.cacheKey as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        let generated = await Self.generateThumbnail(for: item.url, maxPixelSize: Self.thumbnailMaxPixelSize)
        if let generated {
            cache.setObject(generated, forKey: key)
        }
        return generated
    }

    @concurrent
    private static func generateThumbnail(for url: URL, maxPixelSize: Int) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
    }
}
