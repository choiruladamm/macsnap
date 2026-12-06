import CoreGraphics
import CoreImage
import Foundation

/// Renders our own original vector pointer cursor and click highlight ripples into `CIImage`s.
///
/// Never uses Apple's private cursor assets; all geometry is synthesized with Core Graphics paths
/// so the cursor stays razor-sharp at any zoom level or export resolution.
nonisolated enum CursorVectorRenderer {
    nonisolated struct PointerGlyph: Sendable {
        let image: CIImage
        /// Offset of the arrow tip from the `CIImage`'s bottom-left origin in pixels.
        let hotspotInImage: CGPoint
    }

    private static let colorSpace = CGColorSpaceCreateDeviceRGB()

    /// Renders our original pointer arrow glyph scaled for `outputHeight` and `cursorSize`.
    ///
    /// Callers can cache the returned `PointerGlyph` across frames as long as `pixelSize` is unchanged.
    static func renderPointerGlyph(pixelHeight: Double) -> PointerGlyph? {
        let clampedHeight = min(max(pixelHeight, 12.0), 192.0)
        // Base vector coordinates span roughly [0, 27] vertically; scale cleanly to requested height.
        let scale = clampedHeight / 27.0
        let pad = ceil(6.0 * scale)
        let canvasW = Int(ceil(22.0 * scale + pad * 2.0))
        let canvasH = Int(ceil(30.0 * scale + pad * 2.0))

        guard let context = CGContext(
            data: nil,
            width: canvasW,
            height: canvasH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        // Convert top-left logical cursor coordinates (tip at 0,0) into bottom-left CGContext coordinates.
        let tipX = pad
        let tipY = Double(canvasH) - pad
        func pt(_ lx: Double, _ ly: Double) -> CGPoint {
            CGPoint(x: tipX + lx * scale, y: tipY - ly * scale)
        }

        let path = CGMutablePath()
        path.move(to: pt(0.0, 0.0))
        path.addLine(to: pt(0.0, 22.8))
        path.addLine(to: pt(5.6, 17.6))
        path.addLine(to: pt(9.8, 26.6))
        path.addLine(to: pt(13.3, 25.0))
        path.addLine(to: pt(9.2, 16.2))
        path.addLine(to: pt(16.6, 15.8))
        path.closeSubpath()

        context.setShouldAntialias(true)
        context.setAllowsAntialiasing(true)
        context.setLineJoin(.round)
        context.setLineCap(.round)

        // Draw crisp white outline with soft drop shadow for legibility on both light and dark UIs.
        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0.0, height: -1.4 * scale),
            blur: 2.6 * scale,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.36)
        )
        context.addPath(path)
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.98))
        context.setLineWidth(2.6 * scale)
        context.strokePath()
        context.restoreGState()

        // Fill interior with deep ink color.
        context.addPath(path)
        context.setFillColor(CGColor(red: 0.07, green: 0.07, blue: 0.09, alpha: 1.0))
        context.fillPath()

        guard let cgImage = context.makeImage() else { return nil }
        return PointerGlyph(
            image: CIImage(cgImage: cgImage),
            hotspotInImage: CGPoint(x: tipX, y: tipY)
        )
    }

    /// Renders an expanding translucent click ripple centered in its returned `CIImage`.
    static func renderClickRipple(
        progress: Double,
        button: RecordingEventLog.MouseButton,
        baseRadius: Double
    ) -> CIImage? {
        let p = min(max(progress, 0.0), 1.0)
        guard p < 0.995 else { return nil }

        // Cubic ease-out radius expansion and smooth alpha fade.
        let eased = 1.0 - pow(1.0 - p, 3.0)
        let alpha = pow(1.0 - p, 1.35)
        let maxRadius = max(8.0, baseRadius * 1.9)
        let currentRadius = max(4.0, baseRadius * (0.30 + 1.48 * eased))
        let lineWidth = max(2.5, baseRadius * 0.16 * (1.0 - 0.35 * p))

        let canvasSize = Int(ceil((maxRadius + lineWidth + 6.0) * 2.0))
        guard canvasSize >= 4,
              let context = CGContext(
                  data: nil,
                  width: canvasSize,
                  height: canvasSize,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        let center = Double(canvasSize) * 0.5
        let ringRect = CGRect(
            x: center - currentRadius,
            y: center - currentRadius,
            width: currentRadius * 2.0,
            height: currentRadius * 2.0
        )

        let (r, g, b): (Double, Double, Double) = switch button {
        case .left: (0.16, 0.56, 1.0)
        case .right: (1.0, 0.58, 0.18)
        case .other: (0.58, 0.42, 0.98)
        }

        context.setShouldAntialias(true)
        context.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 0.24 * alpha))
        context.fillEllipse(in: ringRect)

        // Subtle outer white halo so the colored ripple stays crisp over saturated backgrounds.
        context.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.65 * alpha))
        context.setLineWidth(lineWidth + 2.0)
        context.strokeEllipse(in: ringRect)

        context.setStrokeColor(CGColor(red: r, green: g, blue: b, alpha: 0.95 * alpha))
        context.setLineWidth(lineWidth)
        context.strokeEllipse(in: ringRect)

        guard let cgImage = context.makeImage() else { return nil }
        return CIImage(cgImage: cgImage)
    }

    /// Computes a consistent output-space cursor height in pixels for a given output frame height.
    static func pointerPixelHeight(forOutputHeight outputHeight: Double, size: RecordingCursorSize) -> Double {
        let baseAt1080p = 32.0
        let resolutionScale = max(0.5, outputHeight / 1080.0)
        return baseAt1080p * resolutionScale * size.scaleMultiplier
    }
}
