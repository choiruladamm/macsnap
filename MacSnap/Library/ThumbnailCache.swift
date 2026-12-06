import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

/// Generates downsampled ImageIO and AVFoundation thumbnails off the main actor and caches them in memory.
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
        let generated: CGImage? = if item.isVideo {
            await Self.generateVideoThumbnail(for: item.url, maxPixelSize: Self.thumbnailMaxPixelSize)
        } else {
            await Self.generateImageThumbnail(for: item.url, maxPixelSize: Self.thumbnailMaxPixelSize)
        }
        if let generated {
            cache.setObject(generated, forKey: key)
        }
        return generated
    }

    @concurrent
    private static func generateImageThumbnail(for url: URL, maxPixelSize: Int) async -> CGImage? {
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

    @concurrent
    private static func generateVideoThumbnail(for url: URL, maxPixelSize: Int) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)

        let targetTime = CMTime(seconds: 0.1, preferredTimescale: 600)
        if let result = try? await generator.image(at: targetTime) {
            return result.image
        }
        return (try? await generator.image(at: .zero))?.image
    }
}
