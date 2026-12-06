import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

/// Renders compact rounded thumbnails off the main actor for menu bar items,
/// using the system separator color resolved for the current appearance.
enum MenuThumbnailRenderer {
    struct AppearanceStyle: Equatable, Sendable {
        let appearanceName: NSAppearance.Name
        let increaseContrast: Bool
    }

    nonisolated static let pointWidth = 32.0
    nonisolated static let pointHeight = 22.0
    private nonisolated static let scale = 2.0
    private nonisolated static let cornerRadius = 4.0

    static func currentAppearanceStyle() -> AppearanceStyle {
        let appearance = NSApplication.shared.effectiveAppearance
        let matched = appearance.bestMatch(from: [
            .aqua,
            .darkAqua,
            .accessibilityHighContrastAqua,
            .accessibilityHighContrastDarkAqua,
        ]) ?? appearance.name
        return AppearanceStyle(
            appearanceName: matched,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        )
    }

    static func resolvedBorderColor() -> CGColor {
        var color = NSColor.separatorColor.cgColor
        NSApplication.shared.effectiveAppearance.performAsCurrentDrawingAppearance {
            color = NSColor.separatorColor.cgColor
        }
        return color
    }

    @concurrent
    static func render(
        url: URL,
        borderColor: CGColor,
        increaseContrast: Bool = false
    ) async -> CGImage? {
        guard !Task.isCancelled else { return nil }

        let pixelWidth = Int(pointWidth * scale)
        let pixelHeight = Int(pointHeight * scale)
        let maxDimension = max(pixelWidth, pixelHeight) * 2

        let sourceImage: CGImage?
        if RecordingFileNaming.isRecordingFile(url) {
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: maxDimension, height: maxDimension)
            let targetTime = CMTime(seconds: 0.1, preferredTimescale: 600)
            if let result = try? await generator.image(at: targetTime) {
                sourceImage = result.image
            } else {
                sourceImage = (try? await generator.image(at: .zero))?.image
            }
        } else {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            if let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) {
                let thumbOptions: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxDimension,
                ]
                sourceImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
            } else {
                sourceImage = nil
            }
        }

        guard let image = sourceImage,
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

        // Semantic separator hairline resolved for the menu's effective appearance and contrast setting.
        context.resetClip()
        let borderWidth = increaseContrast ? 2.0 : 1.0
        let inset = borderWidth / 2.0
        let strokeRect = bounds.insetBy(dx: inset, dy: inset)
        let strokePath = CGPath(
            roundedRect: strokeRect,
            cornerWidth: max(radius - inset, 0),
            cornerHeight: max(radius - inset, 0),
            transform: nil
        )
        context.addPath(strokePath)
        context.setStrokeColor(borderColor)
        context.setLineWidth(borderWidth)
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
