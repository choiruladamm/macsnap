import CoreGraphics
import Foundation

/// Incrementally stitches same-size frames captured while scrolling down into one tall image.
///
/// Overlap is found by matching row signatures, not by assuming a scroll delta. Blank or repeating
/// overlaps are reported as ambiguous instead of being glued at a guess. Sticky header and footer
/// rows are detected for every frame pair, so bars that appear, change or are translucent are kept
/// once. Memory stays bounded: only the stitched strip and the previous frame's row signatures are kept.
nonisolated struct ScrollStitcher: Sendable {
    let config: ScrollStitcherConfig

    private(set) var frameWidth = 0
    private(set) var frameHeight = 0
    /// Sticky rows at the top / bottom found by the last stitched frame pair.
    private(set) var stickyHeaderRows: Int?
    private(set) var stickyFooterRows: Int?
    private(set) var isHeightLimitReached = false

    private var colorSpace: CGColorSpace?
    /// Output pixels so far (RGBA8 premultiplied, `frameWidth * 4` bytes per row). Always ends with
    /// the last stitched frame's bottom row; its footer rows are swapped out on the next append.
    private var strip: [UInt8] = []
    private var previous: ScrollRowSignatures?
    private var lastDelta: Int?

    init(config: ScrollStitcherConfig = .default) {
        self.config = config
    }

    /// Height of the image `result()` would return.
    var stitchedHeight: Int {
        frameWidth > 0 ? strip.count / (frameWidth * 4) : 0
    }

    mutating func append(frame: CGImage) -> ScrollStitchAppendResult {
        guard !isHeightLimitReached else { return .heightLimitReached }
        let width = frame.width
        let height = frame.height

        guard let previous else {
            guard width > 0, height > 0 else { return .invalidFrame }
            guard height <= config.maxOutputHeight else {
                isHeightLimitReached = true
                return .heightLimitReached
            }
            let space = Self.workingColorSpace(for: frame)
            guard let pixels = Self.rgbaPixels(of: frame, colorSpace: space) else { return .invalidFrame }
            colorSpace = space
            frameWidth = width
            frameHeight = height
            self.previous = signatures(of: pixels)
            strip = pixels
            return .appended(newRows: height)
        }

        guard width == frameWidth, height == frameHeight, let colorSpace,
              let pixels = Self.rgbaPixels(of: frame, colorSpace: colorSpace)
        else { return .invalidFrame }
        let current = signatures(of: pixels)

        // Skip the sticky rows the last pair found; if that fails (a bar went away), compare everything.
        var overlap = previous.overlap(
            with: current,
            top: stickyHeaderRows ?? 0,
            bottom: height - (stickyFooterRows ?? 0),
            hint: lastDelta,
            config: config
        )
        if (stickyHeaderRows ?? 0) + (stickyFooterRows ?? 0) > 0, !overlap.isDelta {
            overlap = previous.overlap(with: current, top: 0, bottom: height, hint: lastDelta, config: config)
        }
        let delta: Int
        switch overlap {
        case .ambiguous: return .ambiguousOverlap
        case .none: return .noOverlap
        case .delta(0): return .skippedNoScroll
        case .delta(let found): delta = found
        }
        guard stitchedHeight + delta <= config.maxOutputHeight else {
            isHeightLimitReached = true
            return .heightLimitReached
        }

        // Swap the previous frame's footer rows for this frame's rows from the same page position on:
        // the new content plus this frame's footer.
        let sticky = previous.stickyRows(with: current, delta: delta)
        let rowBytes = width * 4
        strip.removeLast(sticky.footer * rowBytes)
        pixels.withUnsafeBufferPointer { source in
            strip.append(contentsOf: UnsafeBufferPointer(rebasing: source[((height - sticky.footer - delta) * rowBytes)...]))
        }
        stickyHeaderRows = sticky.header
        stickyFooterRows = sticky.footer
        lastDelta = delta
        self.previous = current
        return .appended(newRows: delta)
    }

    /// The stitched image so far, or `nil` before the first frame. It copies the whole strip
    /// (about 10 ms for a 13 000 px tall Retina capture), so call it once when the capture ends,
    /// not for every live preview update.
    func result() -> CGImage? {
        guard frameWidth > 0, let colorSpace,
              let provider = CGDataProvider(data: Data(strip) as CFData)
        else { return nil }
        return CGImage(
            width: frameWidth,
            height: stitchedHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: frameWidth * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private func signatures(of pixels: [UInt8]) -> ScrollRowSignatures {
        pixels.withUnsafeBytes {
            ScrollRowSignatures(rgba: $0, width: frameWidth, height: frameHeight, config: config)
        }
    }

    /// The frame's own RGB space when an 8-bit context can use it; extended-range (HDR, float)
    /// spaces fall back to Display P3 for wide-gamut sources, sRGB otherwise.
    private static func workingColorSpace(for frame: CGImage) -> CGColorSpace {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let space = frame.colorSpace, space.model == .rgb else { return srgb }
        if CGColorSpaceUsesExtendedRange(space) {
            return space.isWideGamutRGB ? CGColorSpace(name: CGColorSpace.displayP3)! : srgb
        }
        let usable = CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) != nil
        return usable ? space : srgb
    }

    /// Copies `image` into tightly packed RGBA8 rows in `colorSpace` (an exact copy when the formats already match).
    private static func rgbaPixels(of image: CGImage, colorSpace: CGColorSpace) -> [UInt8]? {
        let width = image.width
        let height = image.height
        var drawn = false
        // The copy blend mode writes every byte, so the buffer needs no zero fill.
        let pixels = [UInt8](unsafeUninitializedCapacity: width * height * 4) { buffer, initializedCount in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                buffer.initialize(repeating: 0)
                initializedCount = buffer.count
                return
            }
            context.setBlendMode(.copy)
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            initializedCount = buffer.count
            drawn = true
        }
        return drawn ? pixels : nil
    }
}
