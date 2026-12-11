import CoreGraphics
import Foundation

/// Incrementally stitches same-size frames captured while scrolling down into one tall image.
///
/// Overlap is found by matching row signatures, not by assuming a scroll delta. Sticky header and
/// footer rows (equal at the top/bottom of consecutive frames) appear once in the output. Memory
/// stays bounded: only the stitched strip and the previous frame's row signatures are kept.
nonisolated struct ScrollStitcher: Sendable {
    let config: ScrollStitcherConfig

    private(set) var frameWidth = 0
    private(set) var frameHeight = 0
    /// Sticky rows at the top / bottom, known once the first scrolled frame is stitched.
    private(set) var stickyHeaderRows: Int?
    private(set) var stickyFooterRows: Int?
    private(set) var isHeightLimitReached = false

    private var colorSpace: CGColorSpace?
    /// Output pixels so far (RGBA8 premultiplied, `frameWidth * 4` bytes per row). Ends with the
    /// latest frame's footer rows, which are swapped out on every append.
    private var strip: [UInt8] = []
    private var previous: ScrollRowSignatures?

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
            let space = frame.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
                ?? CGColorSpace(name: CGColorSpace.sRGB)!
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

        let header: Int
        let footer: Int
        if let stickyHeaderRows, let stickyFooterRows {
            header = stickyHeaderRows
            footer = stickyFooterRows
        } else {
            header = previous.matchingEdgeRows(with: current, fromTop: true)
            guard header < height else { return .skippedNoScroll }
            footer = previous.matchingEdgeRows(with: current, fromTop: false)
        }

        guard let delta = previous.bestScrollDelta(
            to: current, top: header, count: height - header - footer, config: config
        ) else { return .noOverlap }
        guard delta > 0 else { return .skippedNoScroll }
        guard stitchedHeight + delta <= config.maxOutputHeight else {
            isHeightLimitReached = true
            return .heightLimitReached
        }

        // Swap the old footer for the new content rows plus this frame's footer.
        let rowBytes = width * 4
        let previousFooter = stickyFooterRows ?? footer
        strip.removeLast(previousFooter * rowBytes)
        pixels.withUnsafeBufferPointer { source in
            strip.append(contentsOf: UnsafeBufferPointer(rebasing: source[((height - footer - delta) * rowBytes)...]))
        }
        stickyHeaderRows = header
        stickyFooterRows = footer
        self.previous = current
        return .appended(newRows: delta)
    }

    /// The stitched image so far, or `nil` before the first frame.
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
            ScrollRowSignatures(rgba: $0, width: frameWidth, height: frameHeight, tolerance: config.rowTolerance)
        }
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
