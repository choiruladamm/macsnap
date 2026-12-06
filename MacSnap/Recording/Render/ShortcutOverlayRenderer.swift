import CoreGraphics
import CoreImage
import CoreText
import Foundation

/// Renders a native macOS frosted-material keycap pill (`"⌘C"`, `"⇧⌘4"`, `"⌘Z ×3"`) in output
/// coordinates so auto-zoom never distorts or clips it.
nonisolated enum ShortcutOverlayRenderer {
    nonisolated struct PillAssets: Sendable {
        let pillMask: CIImage
        let shadow: CIImage
        let foreground: CIImage
        let canvasSize: CGSize
        let pillRectInCanvas: CGRect
    }

    private static let colorSpace = CGColorSpaceCreateDeviceRGB()

    /// Renders cacheable mask, shadow, and foreground pill bitmaps for `display` + `repeatCount`
    /// scaled proportionally to `outputHeight`.
    static func renderPillAssets(
        display: String,
        repeatCount: Int,
        outputHeight: Double
    ) -> PillAssets? {
        guard !display.isEmpty, outputHeight >= 2 else { return nil }

        let scale = max(0.5, outputHeight / 1080.0)
        let primaryFont = makeSystemFont(size: 27.0 * scale, weight: 0.23, monospacedDigits: false)
        let badgeFont = makeSystemFont(size: 20.0 * scale, weight: 0.20, monospacedDigits: true)

        let primaryLine = makeLine(
            text: display,
            font: primaryFont,
            color: CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.98),
            tracking: 1.4 * scale
        )
        let primaryBounds = measuredTypographicBounds(for: primaryLine)

        let badgeLine: CTLine?
        let badgeBounds: CGRect
        let badgeTextPaddingX = 8.0 * scale
        let badgeGap = 11.0 * scale
        let badgeHeight = 29.0 * scale
        let badgeWidth: Double

        if repeatCount > 1 {
            let line = makeLine(
                text: "×\(repeatCount)",
                font: badgeFont,
                color: CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.90),
                tracking: 0.3 * scale
            )
            let bounds = measuredTypographicBounds(for: line)
            badgeLine = line
            badgeBounds = bounds
            badgeWidth = ceil(Double(bounds.width) + badgeTextPaddingX * 2.0)
        } else {
            badgeLine = nil
            badgeBounds = .zero
            badgeWidth = 0.0
        }

        let paddingX = 22.0 * scale
        let paddingY = 12.0 * scale
        let contentWidth = ceil(Double(primaryBounds.width)) + (badgeLine != nil ? badgeGap + badgeWidth : 0.0)
        let pillWidth = max(68.0 * scale, ceil(contentWidth + paddingX * 2.0))
        let pillHeight = max(54.0 * scale, ceil(max(Double(primaryBounds.height), badgeHeight) + paddingY * 2.0))
        let cornerRadius = min(15.0 * scale, pillHeight * 0.5)

        let shadowBlur = 16.0 * scale
        let shadowOffsetY = -5.0 * scale
        let margin = ceil(shadowBlur * 1.6 + abs(shadowOffsetY) + 4.0 * scale)

        let canvasW = Int(ceil(pillWidth + margin * 2.0))
        let canvasH = Int(ceil(pillHeight + margin * 2.0))
        guard canvasW >= 4, canvasH >= 4 else { return nil }

        let pillRect = CGRect(
            x: (Double(canvasW) - pillWidth) * 0.5,
            y: (Double(canvasH) - pillHeight) * 0.5,
            width: pillWidth,
            height: pillHeight
        )
        let pillPath = CGPath(
            roundedRect: pillRect,
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )

        guard let maskImage = renderMask(width: canvasW, height: canvasH, pillPath: pillPath),
              let shadowImage = renderShadow(
                  width: canvasW,
                  height: canvasH,
                  pillPath: pillPath,
                  blur: shadowBlur,
                  offsetY: shadowOffsetY
              ),
              let foregroundImage = renderForeground(
                  width: canvasW,
                  height: canvasH,
                  pillRect: pillRect,
                  pillPath: pillPath,
                  cornerRadius: cornerRadius,
                  scale: scale,
                  primaryLine: primaryLine,
                  primaryBounds: primaryBounds,
                  badgeLine: badgeLine,
                  badgeBounds: badgeBounds,
                  badgeGap: badgeGap,
                  badgeWidth: badgeWidth,
                  badgeHeight: badgeHeight
              ) else {
            return nil
        }

        return PillAssets(
            pillMask: maskImage,
            shadow: shadowImage,
            foreground: foregroundImage,
            canvasSize: CGSize(width: canvasW, height: canvasH),
            pillRectInCanvas: pillRect
        )
    }

    /// Composites the frosted keycap pill near the bottom center of `baseImage` in output coordinates.
    static func composite(
        state: ShortcutOverlayState,
        onto baseImage: CIImage,
        outputSize: CGSize,
        assets: PillAssets
    ) -> CIImage {
        let opacity = min(max(state.opacity, 0.0), 1.0)
        guard opacity > 0.005 else { return baseImage }

        let outputBounds = CGRect(origin: .zero, size: outputSize)
        let scale = max(0.5, Double(outputSize.height) / 1080.0)
        let bottomMargin = 56.0 * scale

        let canvasOriginX = ((Double(outputSize.width) - Double(assets.canvasSize.width)) * 0.5).rounded()
        let canvasOriginY = (bottomMargin - Double(assets.pillRectInCanvas.minY)).rounded()
        let translation = CGAffineTransform(translationX: canvasOriginX, y: canvasOriginY)

        let pillRectInOutput = assets.pillRectInCanvas.applying(translation)
        let canvasRectInOutput = CGRect(
            x: canvasOriginX,
            y: canvasOriginY,
            width: Double(assets.canvasSize.width),
            height: Double(assets.canvasSize.height)
        )

        // 1. Frosted backdrop: blur the underlying output frame and clip to the rounded pill mask.
        let blurRadius = 18.0 * scale
        let blurredBackdrop: CIImage
        if let blurFilter = CIFilter(name: "CIGaussianBlur") {
            blurFilter.setValue(baseImage.clampedToExtent(), forKey: kCIInputImageKey)
            blurFilter.setValue(blurRadius, forKey: kCIInputRadiusKey)
            blurredBackdrop = (blurFilter.outputImage ?? baseImage).cropped(to: pillRectInOutput)
        } else {
            blurredBackdrop = baseImage.cropped(to: pillRectInOutput)
        }

        let clearCanvas = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: canvasRectInOutput)
        let positionedMask = assets.pillMask.transformed(by: translation)
        let maskedBackdrop: CIImage
        if let maskFilter = CIFilter(name: "CIBlendWithAlphaMask") {
            maskFilter.setValue(blurredBackdrop, forKey: kCIInputImageKey)
            maskFilter.setValue(clearCanvas, forKey: kCIInputBackgroundImageKey)
            maskFilter.setValue(positionedMask, forKey: kCIInputMaskImageKey)
            maskedBackdrop = maskFilter.outputImage ?? clearCanvas
        } else {
            maskedBackdrop = clearCanvas
        }

        // 2. Stack shadow -> frosted blurred backdrop -> tinted glass fill + rim + SF Pro text.
        let positionedShadow = assets.shadow.transformed(by: translation)
        let positionedForeground = assets.foreground.transformed(by: translation)
        var composedPill = positionedForeground
            .composited(over: maskedBackdrop)
            .composited(over: positionedShadow)

        // 3. Apply fade-in / fade-out opacity uniformly to shadow, material, and glyphs.
        if opacity < 0.999,
           let alphaFilter = CIFilter(name: "CIColorMatrix") {
            alphaFilter.setValue(composedPill, forKey: kCIInputImageKey)
            alphaFilter.setValue(CIVector(x: 0, y: 0, z: 0, w: opacity), forKey: "inputAVector")
            if let faded = alphaFilter.outputImage {
                composedPill = faded
            }
        }

        return composedPill
            .composited(over: baseImage)
            .cropped(to: outputBounds)
    }

    private static func renderMask(width: Int, height: Int, pillPath: CGPath) -> CIImage? {
        guard let context = makeContext(width: width, height: height) else { return nil }
        context.setShouldAntialias(true)
        context.addPath(pillPath)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fillPath()
        guard let cgImage = context.makeImage() else { return nil }
        return CIImage(cgImage: cgImage)
    }

    private static func renderShadow(
        width: Int,
        height: Int,
        pillPath: CGPath,
        blur: Double,
        offsetY: Double
    ) -> CIImage? {
        guard let context = makeContext(width: width, height: height) else { return nil }
        context.setShouldAntialias(true)
        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0.0, height: offsetY),
            blur: blur,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.34)
        )
        context.addPath(pillPath)
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.85))
        context.fillPath()
        context.restoreGState()

        // Punch out the interior so the shadow only lives outside the translucent pill.
        context.setBlendMode(.clear)
        context.addPath(pillPath)
        context.fillPath()

        guard let cgImage = context.makeImage() else { return nil }
        return CIImage(cgImage: cgImage)
    }

    private static func renderForeground(
        width: Int,
        height: Int,
        pillRect: CGRect,
        pillPath: CGPath,
        cornerRadius: Double,
        scale: Double,
        primaryLine: CTLine,
        primaryBounds: CGRect,
        badgeLine: CTLine?,
        badgeBounds: CGRect,
        badgeGap: Double,
        badgeWidth: Double,
        badgeHeight: Double
    ) -> CIImage? {
        guard let context = makeContext(width: width, height: height) else { return nil }
        context.setShouldAntialias(true)
        context.setAllowsAntialiasing(true)
        context.setAllowsFontSmoothing(true)
        context.setShouldSmoothFonts(true)

        // Dark frosted macOS HUD tint tuned for Core Image's linear working space so white glyphs
        // maintain >= 7:1 WCAG AAA contrast even over pure white video frames.
        context.saveGState()
        context.addPath(pillPath)
        context.clip()

        context.setFillColor(CGColor(red: 0.05, green: 0.05, blue: 0.07, alpha: 0.94))
        context.fill(pillRect)

        // Subtle top glass sheen gradient.
        let sheenColors = [
            CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.045),
            CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.0),
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: sheenColors, locations: [0.0, 0.45]) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: pillRect.midX, y: pillRect.maxY),
                end: CGPoint(x: pillRect.midX, y: pillRect.minY),
                options: []
            )
        }
        context.restoreGState()

        // Outer hairline dark edge for crisp definition against bright light-mode content.
        let outerInset = 0.5 * scale
        let outerRect = pillRect.insetBy(dx: -outerInset, dy: -outerInset)
        let outerPath = CGPath(
            roundedRect: outerRect,
            cornerWidth: cornerRadius + outerInset,
            cornerHeight: cornerRadius + outerInset,
            transform: nil
        )
        context.addPath(outerPath)
        context.setStrokeColor(CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.28))
        context.setLineWidth(1.0 * scale)
        context.strokePath()

        // Inner specular rim highlight for clean separation against dark-mode content.
        let innerInset = 0.75 * scale
        let innerRect = pillRect.insetBy(dx: innerInset, dy: innerInset)
        let innerPath = CGPath(
            roundedRect: innerRect,
            cornerWidth: max(0, cornerRadius - innerInset),
            cornerHeight: max(0, cornerRadius - innerInset),
            transform: nil
        )
        context.addPath(innerPath)
        context.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.24))
        context.setLineWidth(1.25 * scale)
        context.strokePath()

        // Lay out primary shortcut text and optional repeat badge centered inside `pillRect`.
        let totalContentWidth = Double(primaryBounds.width) + (badgeLine != nil ? badgeGap + badgeWidth : 0.0)
        let startX = Double(pillRect.midX) - totalContentWidth * 0.5

        let primaryOriginX = startX - Double(primaryBounds.minX)
        let primaryOriginY = Double(pillRect.midY) - Double(primaryBounds.midY)
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: primaryOriginX, y: primaryOriginY)
        CTLineDraw(primaryLine, context)

        if let badgeLine {
            let badgeRect = CGRect(
                x: startX + Double(primaryBounds.width) + badgeGap,
                y: Double(pillRect.midY) - badgeHeight * 0.5,
                width: badgeWidth,
                height: badgeHeight
            )
            let badgePath = CGPath(
                roundedRect: badgeRect,
                cornerWidth: badgeHeight * 0.5,
                cornerHeight: badgeHeight * 0.5,
                transform: nil
            )
            context.addPath(badgePath)
            context.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.16))
            context.fillPath()

            let badgeOriginX = Double(badgeRect.midX) - Double(badgeBounds.midX)
            let badgeOriginY = Double(badgeRect.midY) - Double(badgeBounds.midY)
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: badgeOriginX, y: badgeOriginY)
            CTLineDraw(badgeLine, context)
        }

        guard let cgImage = context.makeImage() else { return nil }
        return CIImage(cgImage: cgImage)
    }

    private static func makeContext(width: Int, height: Int) -> CGContext? {
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }

    private static func makeSystemFont(size: Double, weight: Double, monospacedDigits: Bool) -> CTFont {
        let baseFont = CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("HelveticaNeue" as CFString, size, nil)
        let baseDescriptor = CTFontCopyFontDescriptor(baseFont)

        var attributes: [CFString: Any] = [
            kCTFontTraitsAttribute: [
                kCTFontWeightTrait: weight,
            ] as CFDictionary,
        ]
        if monospacedDigits {
            let feature: [CFString: Int] = [
                kCTFontFeatureTypeIdentifierKey: kNumberSpacingType,
                kCTFontFeatureSelectorIdentifierKey: kMonospacedNumbersSelector,
            ]
            attributes[kCTFontFeatureSettingsAttribute] = [feature] as CFArray
        }

        let weightedDescriptor = CTFontDescriptorCreateCopyWithAttributes(baseDescriptor, attributes as CFDictionary)
        return CTFontCreateWithFontDescriptor(weightedDescriptor, size, nil)
    }

    private static func makeLine(
        text: String,
        font: CTFont,
        color: CGColor,
        tracking: Double
    ) -> CTLine {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTKernAttributeName as String): tracking,
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)
        return CTLineCreateWithAttributedString(attributed as CFAttributedString)
    }

    private static func measuredTypographicBounds(for line: CTLine) -> CGRect {
        let glyphBounds = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds, .useOpticalBounds])
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let advanceWidth = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        let width = max(Double(glyphBounds.width), advanceWidth)
        let height = max(Double(glyphBounds.height), Double(ascent + descent) * 0.72)
        return CGRect(
            x: Double(glyphBounds.minX),
            y: Double(glyphBounds.minY),
            width: width,
            height: height
        )
    }
}
