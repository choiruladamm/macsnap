import CoreGraphics
import Foundation
import ImageIO

/// Renders compact rounded thumbnails off the main actor for menu bar items.
enum MenuThumbnailRenderer {
    nonisolated static let pointWidth = 32.0
    nonisolated static let pointHeight = 22.0
    private nonisolated static let scale = 2.0
    private nonisolated static let cornerRadius = 4.0

    @concurrent
    static func render(url: URL) async -> CGImage? {
        guard !Task.isCancelled else { return nil }

        let pixelWidth = Int(pointWidth * scale)
        let pixelHeight = Int(pointHeight * scale)
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(pixelWidth, pixelHeight) * 2,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary),
              let context = CGContext(
                  data: nil,
                  width: pixelWidth,
                  height: pixelHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        context.interpolationQuality = .high
        let bounds = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        let radius = cornerRadius * scale
        let clipPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.addPath(clipPath)
        context.clip()

        let aspectFillRect = aspectFill(
            sourceSize: CGSize(width: image.width, height: image.height),
            in: bounds
        )
        context.draw(image, in: aspectFillRect)

        // Subtle neutral hairline so light captures stay distinct on light menus and dark on dark menus.
        context.resetClip()
        let strokeRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let strokePath = CGPath(
            roundedRect: strokeRect,
            cornerWidth: max(radius - 0.5, 0),
            cornerHeight: max(radius - 0.5, 0),
            transform: nil
        )
        context.addPath(strokePath)
        context.setStrokeColor(CGColor(gray: 0.5, alpha: 0.3))
        context.setLineWidth(1)
        context.strokePath()

        return context.makeImage()
    }

    private nonisolated static func aspectFill(sourceSize: CGSize, in bounds: CGRect) -> CGRect {
        guard sourceSize.width > 0, sourceSize.height > 0 else { return bounds }
        let widthRatio = bounds.width / sourceSize.width
        let heightRatio = bounds.height / sourceSize.height
        let fillScale = max(widthRatio, heightRatio)
        let drawWidth = sourceSize.width * fillScale
        let drawHeight = sourceSize.height * fillScale
        return CGRect(
            x: bounds.midX - drawWidth / 2,
            y: bounds.midY - drawHeight / 2,
            width: drawWidth,
            height: drawHeight
        )
    }
}
