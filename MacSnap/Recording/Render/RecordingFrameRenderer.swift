import CoreGraphics
import CoreImage
import Foundation
import Synchronization

/// Stateless-per-frame Core Image renderer applying camera crop/scale, vector cursor redraw,
/// click highlight ripples, and optional frame styling (background, padding, corner radius, shadow).
///
/// Static per-session glyphs and frame masks are cached behind a `Mutex` so rendering thousands of
/// frames does not reallocate `CGContext`s.
nonisolated final class RecordingFrameRenderer: Sendable {
    private struct PointerCacheKey: Equatable, Sendable {
        let roundedPixelHeight: Int
    }

    private struct FrameAssetsKey: Equatable, Sendable {
        let outputWidth: Int
        let outputHeight: Int
        let contentRect: CGRect
        let style: RecordingFrameStyle
    }

    private struct FrameAssets: Sendable {
        let background: CIImage
        let shadow: CIImage
        let roundedMask: CIImage
    }

    private struct ShortcutPillCacheKey: Equatable, Sendable {
        let display: String
        let repeatCount: Int
        let roundedOutputHeight: Int
    }

    private struct CacheState: Sendable {
        var pointerKey: PointerCacheKey?
        var pointerGlyph: CursorVectorRenderer.PointerGlyph?
        var frameKey: FrameAssetsKey?
        var frameAssets: FrameAssets?
        var shortcutPillKey: ShortcutPillCacheKey?
        var shortcutPillAssets: ShortcutOverlayRenderer.PillAssets?
    }

    private static let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let cache = Mutex<CacheState>(CacheState())

    /// Composes a single frame at `time` (seconds on video timeline) into `plan.outputSize`.
    func renderFrame(
        sourceImage: CIImage,
        at time: Double,
        plan: RecordingRenderPlan
    ) -> CIImage {
        let outputBounds = CGRect(origin: .zero, size: plan.outputSize)
        guard outputBounds.width >= 2, outputBounds.height >= 2 else {
            return sourceImage
        }

        // Normalize source image origin to (0, 0).
        let normalizedSource: CIImage
        if sourceImage.extent.origin != .zero {
            normalizedSource = sourceImage.transformed(
                by: CGAffineTransform(translationX: -sourceImage.extent.origin.x, y: -sourceImage.extent.origin.y)
            )
        } else {
            normalizedSource = sourceImage
        }

        let srcSize = normalizedSource.extent.size
        guard srcSize.width >= 2, srcSize.height >= 2 else {
            return CIImage(color: .black).cropped(to: outputBounds)
        }

        let zoomCameraRect = plan.autoZoomEnabled
            ? plan.cameraTimeline.cameraRect(at: time)
            : .fullFrame
        let cameraRect: CameraRect
        if let aspect = plan.aspect, let reframe = plan.reframeTimeline {
            cameraRect = reframe.cropRect(camera: zoomCameraRect, at: time, sourceSize: srcSize, aspect: aspect)
        } else {
            cameraRect = zoomCameraRect
        }

        let contentRect = resolvedContentRect(
            outputSize: plan.outputSize,
            sourceAspect: plan.aspect?.ratio ?? Double(srcSize.width) / max(1.0, Double(srcSize.height)),
            frameStyle: plan.frameStyle
        )

        // 1. Crop & scale video frame cleanly with edge clamping so borders never bleed transparent pixels.
        let ciCrop = cameraRect.ciCropRect(for: srcSize)
        let safeCropW = max(1.0, Double(ciCrop.width))
        let safeCropH = max(1.0, Double(ciCrop.height))
        let scaleX = Double(contentRect.width) / safeCropW
        let scaleY = Double(contentRect.height) / safeCropH

        let videoTransform = CGAffineTransform(translationX: -ciCrop.minX, y: -ciCrop.minY)
            .concatenating(CGAffineTransform(scaleX: scaleX, y: scaleY))
            .concatenating(CGAffineTransform(translationX: contentRect.minX, y: contentRect.minY))

        var composedVideo = normalizedSource
            .clampedToExtent()
            .transformed(by: videoTransform)
            .cropped(to: contentRect)

        // 2. Overlay click ripples and redrawn vector cursor in output coordinates.
        let cursorState = plan.cursorTimeline.state(at: time)
        composedVideo = overlayCursor(
            cursorState,
            onto: composedVideo,
            cameraRect: cameraRect,
            contentRect: contentRect,
            cursorStyle: plan.cursorStyle
        )
        .cropped(to: contentRect)

        // 3. Optional frame presentation (background gradient/solid, padding, rounded corners, shadow).
        let framedOutput: CIImage
        if plan.frameStyle.isEnabled,
           let assets = frameAssets(outputSize: plan.outputSize, contentRect: contentRect, style: plan.frameStyle) {
            let clearCanvas = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: outputBounds)
            let maskedVideo: CIImage
            if let maskFilter = CIFilter(name: "CIBlendWithAlphaMask") {
                maskFilter.setValue(composedVideo, forKey: kCIInputImageKey)
                maskFilter.setValue(clearCanvas, forKey: kCIInputBackgroundImageKey)
                maskFilter.setValue(assets.roundedMask, forKey: kCIInputMaskImageKey)
                maskedVideo = maskFilter.outputImage ?? composedVideo
            } else {
                maskedVideo = composedVideo
            }

            framedOutput = maskedVideo
                .composited(over: assets.shadow.composited(over: assets.background))
                .cropped(to: outputBounds)
        } else {
            framedOutput = composedVideo.cropped(to: outputBounds)
        }

        // 4. Optional keyboard-shortcut overlay pill drawn in output space (unaffected by auto-zoom).
        guard plan.showKeyboardShortcuts,
              let shortcutState = plan.shortcutTimeline.state(at: time),
              let pillAssets = shortcutPillAssets(
                  display: shortcutState.display,
                  repeatCount: shortcutState.repeatCount,
                  outputHeight: Double(plan.outputSize.height)
              ) else {
            return framedOutput
        }

        return ShortcutOverlayRenderer.composite(
            state: shortcutState,
            onto: framedOutput,
            outputSize: plan.outputSize,
            assets: pillAssets
        )
    }

    private func overlayCursor(
        _ cursorState: CursorFrameState,
        onto video: CIImage,
        cameraRect: CameraRect,
        contentRect: CGRect,
        cursorStyle: RecordingCursorStyle
    ) -> CIImage {
        var result = video
        let pointerHeight = CursorVectorRenderer.pointerPixelHeight(
            forOutputHeight: Double(contentRect.height),
            size: cursorStyle.size
        )

        // Draw click ripples underneath the pointer arrow.
        if cursorStyle.showClickHighlight, !cursorState.ripples.isEmpty {
            let baseRippleRadius = max(14.0, pointerHeight * 0.72)
            for ripple in cursorState.ripples {
                let mapped = mapNormalizedPoint(ripple.position, cameraRect: cameraRect, contentRect: contentRect)
                guard mapped.isNearViewport else { continue }
                if let rippleImage = CursorVectorRenderer.renderClickRipple(
                    progress: ripple.progress,
                    button: ripple.button,
                    baseRadius: baseRippleRadius
                ) {
                    let halfW = rippleImage.extent.width * 0.5
                    let halfH = rippleImage.extent.height * 0.5
                    let positioned = rippleImage.transformed(
                        by: CGAffineTransform(
                            translationX: mapped.point.x - halfW,
                            y: mapped.point.y - halfH
                        )
                    )
                    result = positioned.composited(over: result)
                }
            }
        }

        // Draw vector pointer arrow on top.
        guard cursorState.opacity > 0.005 else {
            return result
        }

        let mappedPointer = mapNormalizedPoint(cursorState.position, cameraRect: cameraRect, contentRect: contentRect)
        guard mappedPointer.isNearViewport,
              let glyph = pointerGlyph(pixelHeight: pointerHeight) else {
            return result
        }

        let press = cursorState.pressScale
        var transform = CGAffineTransform(translationX: -glyph.hotspotInImage.x, y: -glyph.hotspotInImage.y)
        if abs(press - 1.0) > 0.002 {
            transform = transform.concatenating(CGAffineTransform(scaleX: press, y: press))
        }
        transform = transform.concatenating(
            CGAffineTransform(translationX: mappedPointer.point.x, y: mappedPointer.point.y)
        )

        var pointerImage = glyph.image.transformed(by: transform)
        if cursorState.opacity < 0.999,
           let alphaFilter = CIFilter(name: "CIColorMatrix") {
            alphaFilter.setValue(pointerImage, forKey: kCIInputImageKey)
            alphaFilter.setValue(CIVector(x: 0, y: 0, z: 0, w: cursorState.opacity), forKey: "inputAVector")
            if let faded = alphaFilter.outputImage {
                pointerImage = faded
            }
        }

        return pointerImage.composited(over: result)
    }

    private func mapNormalizedPoint(
        _ point: ZoomFocusPoint,
        cameraRect: CameraRect,
        contentRect: CGRect
    ) -> (point: CGPoint, isNearViewport: Bool) {
        let u = cameraRect.width > 0 ? (point.x - cameraRect.x) / cameraRect.width : 0.5
        let v = cameraRect.height > 0 ? (point.y - cameraRect.y) / cameraRect.height : 0.5
        let isNear = u >= -0.2 && u <= 1.2 && v >= -0.2 && v <= 1.2
        let outX = Double(contentRect.minX) + u * Double(contentRect.width)
        let outY = Double(contentRect.minY) + (1.0 - v) * Double(contentRect.height)
        return (CGPoint(x: outX, y: outY), isNear)
    }

    private func resolvedContentRect(
        outputSize: CGSize,
        sourceAspect srcAspect: Double,
        frameStyle: RecordingFrameStyle
    ) -> CGRect {
        let outW = Double(outputSize.width)
        let outH = Double(outputSize.height)
        guard frameStyle.isEnabled else {
            return CGRect(x: 0, y: 0, width: outW, height: outH)
        }

        let padding = min(max(frameStyle.paddingFraction, 0.0), 0.25)
        let availW = max(2.0, outW * (1.0 - padding * 2.0))
        let availH = max(2.0, outH * (1.0 - padding * 2.0))

        let fittedW: Double
        let fittedH: Double
        if availW / availH > srcAspect {
            fittedH = availH
            fittedW = availH * srcAspect
        } else {
            fittedW = availW
            fittedH = availW / srcAspect
        }

        let originX = ((outW - fittedW) * 0.5).rounded()
        let originY = ((outH - fittedH) * 0.5).rounded()
        return CGRect(x: originX, y: originY, width: fittedW.rounded(), height: fittedH.rounded())
    }

    private func pointerGlyph(pixelHeight: Double) -> CursorVectorRenderer.PointerGlyph? {
        let roundedHeight = max(12, Int(pixelHeight.rounded()))
        let key = PointerCacheKey(roundedPixelHeight: roundedHeight)

        if let cached = cache.withLock({ state -> CursorVectorRenderer.PointerGlyph? in
            state.pointerKey == key ? state.pointerGlyph : nil
        }) {
            return cached
        }

        guard let rendered = CursorVectorRenderer.renderPointerGlyph(pixelHeight: Double(roundedHeight)) else {
            return nil
        }

        cache.withLock { state in
            state.pointerKey = key
            state.pointerGlyph = rendered
        }
        return rendered
    }

    private func shortcutPillAssets(
        display: String,
        repeatCount: Int,
        outputHeight: Double
    ) -> ShortcutOverlayRenderer.PillAssets? {
        let roundedHeight = max(2, Int(outputHeight.rounded()))
        let key = ShortcutPillCacheKey(
            display: display,
            repeatCount: repeatCount,
            roundedOutputHeight: roundedHeight
        )

        if let cached = cache.withLock({ state -> ShortcutOverlayRenderer.PillAssets? in
            state.shortcutPillKey == key ? state.shortcutPillAssets : nil
        }) {
            return cached
        }

        guard let rendered = ShortcutOverlayRenderer.renderPillAssets(
            display: display,
            repeatCount: repeatCount,
            outputHeight: Double(roundedHeight)
        ) else {
            return nil
        }

        cache.withLock { state in
            state.shortcutPillKey = key
            state.shortcutPillAssets = rendered
        }
        return rendered
    }

    private func frameAssets(
        outputSize: CGSize,
        contentRect: CGRect,
        style: RecordingFrameStyle
    ) -> FrameAssets? {
        let outW = Int(outputSize.width.rounded())
        let outH = Int(outputSize.height.rounded())
        let key = FrameAssetsKey(
            outputWidth: outW,
            outputHeight: outH,
            contentRect: contentRect,
            style: style
        )

        if let cached = cache.withLock({ state -> FrameAssets? in
            state.frameKey == key ? state.frameAssets : nil
        }) {
            return cached
        }

        let scaleFactor = max(0.5, Double(outH) / 1080.0)
        let cornerRadius = max(0.0, style.cornerRadius * scaleFactor)
        let shadowRadius = max(0.0, style.shadowRadius * scaleFactor)

        guard let background = renderBackground(width: outW, height: outH, background: style.background),
              let roundedMask = renderRoundedMask(width: outW, height: outH, rect: contentRect, cornerRadius: cornerRadius),
              let shadow = renderShadow(
                  width: outW,
                  height: outH,
                  rect: contentRect,
                  cornerRadius: cornerRadius,
                  shadowRadius: shadowRadius,
                  shadowOpacity: style.shadowOpacity
              ) else {
            return nil
        }

        let assets = FrameAssets(background: background, shadow: shadow, roundedMask: roundedMask)
        cache.withLock { state in
            state.frameKey = key
            state.frameAssets = assets
        }
        return assets
    }

    private func renderBackground(width: Int, height: Int, background: RecordingFrameStyle.Background) -> CIImage? {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: Self.colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        switch background {
        case let .solid(color):
            context.setFillColor(CGColor(red: color.red, green: color.green, blue: color.blue, alpha: color.alpha))
            context.fill(rect)
        case let .gradient(topLeading, bottomTrailing):
            let colors = [
                CGColor(red: topLeading.red, green: topLeading.green, blue: topLeading.blue, alpha: topLeading.alpha),
                CGColor(red: bottomTrailing.red, green: bottomTrailing.green, blue: bottomTrailing.blue, alpha: bottomTrailing.alpha),
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: Self.colorSpace, colors: colors, locations: [0.0, 1.0]) {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: Double(height)),
                    end: CGPoint(x: Double(width), y: 0),
                    options: []
                )
            }
        }

        guard let cgImage = context.makeImage() else { return nil }
        return CIImage(cgImage: cgImage)
    }

    private func renderRoundedMask(width: Int, height: Int, rect: CGRect, cornerRadius: Double) -> CIImage? {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: Self.colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let clampedRadius = min(cornerRadius, min(Double(rect.width), Double(rect.height)) * 0.5)
        let path = CGPath(roundedRect: rect, cornerWidth: clampedRadius, cornerHeight: clampedRadius, transform: nil)
        context.setShouldAntialias(true)
        context.addPath(path)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fillPath()

        guard let cgImage = context.makeImage() else { return nil }
        return CIImage(cgImage: cgImage)
    }

    private func renderShadow(
        width: Int,
        height: Int,
        rect: CGRect,
        cornerRadius: Double,
        shadowRadius: Double,
        shadowOpacity: Double
    ) -> CIImage? {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: Self.colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let clampedRadius = min(cornerRadius, min(Double(rect.width), Double(rect.height)) * 0.5)
        let path = CGPath(roundedRect: rect, cornerWidth: clampedRadius, cornerHeight: clampedRadius, transform: nil)
        let alpha = min(max(shadowOpacity, 0.0), 1.0)
        if shadowRadius > 0.5 && alpha > 0.005 {
            context.setShadow(
                offset: CGSize(width: 0.0, height: -shadowRadius * 0.25),
                blur: shadowRadius,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: alpha)
            )
            context.addPath(path)
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            context.fillPath()
        }

        guard let cgImage = context.makeImage() else { return nil }
        return CIImage(cgImage: cgImage)
    }
}
