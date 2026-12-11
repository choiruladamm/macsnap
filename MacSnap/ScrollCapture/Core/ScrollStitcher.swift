import CoreGraphics
import Foundation

/// Incrementally stitches same-size frames captured while scrolling down into one tall image.
///
/// Overlap is found by matching row signatures, not by assuming a scroll delta. Blank or repeating
/// overlaps are reported as ambiguous instead of being glued at a guess. Sticky header and footer
/// rows are detected for every frame pair, so bars that appear, change or are translucent are kept
/// once. Memory stays bounded: only the stitched strip and the previous frame's row signatures are kept.
///
/// Pass `expectedDelta` whenever the caller knows roughly how far the content scrolled (an auto-scroll
/// step, or summed scroll-wheel / trackpad deltas in pixels with a tolerance for momentum): only scroll
/// deltas inside it are accepted. Without it the stitcher still works, but repeating content (forms,
/// calendars, grids) is reported as ambiguous far more often, because a delta shifted by one repeat
/// fits as well as the true one.
///
/// After a miss (`.noOverlap` / `.ambiguousOverlap`) the last stitched frame stays the anchor, so
/// scrolling back to it resumes. To carry on from a newer frame instead, call `reanchor(frame:)`:
/// it records a gap in `gaps` so the UI can show where content may be missing.
nonisolated struct ScrollStitcher: Sendable {
    let config: ScrollStitcherConfig

    private(set) var frameWidth = 0
    private(set) var frameHeight = 0
    /// Sticky rows at the top / bottom found by the last stitched frame pair.
    private(set) var stickyHeaderRows: Int?
    private(set) var stickyFooterRows: Int?
    private(set) var isHeightLimitReached = false
    /// Misses (`.noOverlap` / `.ambiguousOverlap`) since the last stitched frame. A UI can ask the
    /// user to scroll back, or offer `reanchor(frame:)`, once this grows.
    private(set) var consecutiveMisses = 0
    /// Output y positions where `reanchor(frame:)` continued from an unmatched frame: content between
    /// the rows above and below each one may be missing.
    private(set) var gaps: [Int] = []

    private var colorSpace: CGColorSpace?
    /// Output pixels so far (RGBA8 premultiplied, `frameWidth * 4` bytes per row). Always ends with
    /// the last stitched frame's bottom row; its footer rows are swapped out on the next append.
    private var strip: [UInt8] = []
    private var previous: ScrollRowSignatures?
    private var lastDelta: Int?

    init(config: ScrollStitcherConfig = .default) {
        self.config = config
    }

    /// Bytes the strip's buffer can hold without moving: the reservation up to the height cap.
    var stripCapacityBytes: Int { strip.capacity }

    /// Height of the image `result()` would return.
    var stitchedHeight: Int {
        frameWidth > 0 ? strip.count / (frameWidth * 4) : 0
    }

    /// Adds `frame`, the next capture after the last stitched frame.
    /// - Parameter expectedDelta: how many pixels the content scrolled since the last stitched frame,
    ///   as a range (estimate ± tolerance). A delta outside it is never accepted.
    mutating func append(frame: CGImage, expectedDelta: ClosedRange<Int>? = nil) -> ScrollStitchAppendResult {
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
            // Reserve up to the cap once: untouched pages cost no memory, and the strip never has to
            // be copied into a doubled buffer as it grows.
            strip.reserveCapacity(config.maxOutputHeight * width * 4)
            strip.append(contentsOf: pixels)
            return .appended(newRows: height)
        }

        guard width == frameWidth, height == frameHeight, let colorSpace,
              let pixels = Self.rgbaPixels(of: frame, colorSpace: colorSpace)
        else { return .invalidFrame }
        return stitch(pixels, current: signatures(of: pixels), after: previous, window: expectedDelta)
    }

    /// Continues the capture from `frame` after matching stalled (a fast flick, an animated region).
    /// It first tries a normal match: if the frame lines up or hasn't scrolled, this is `append` and
    /// no gap is recorded. Only on a real miss is the frame joined below the output without overlap:
    /// the sticky rows the last stitched pair found are kept once, and the join's y position is added
    /// to `gaps`. Later frames are matched against `frame`. Rows that merely look unchanged are not
    /// treated as sticky (on repeating pages they match by coincidence), so right after the first
    /// frame, before any pair, the frame is joined whole and its bars appear again at the gap.
    /// Before the first frame this is a plain `append`.
    mutating func reanchor(frame: CGImage, expectedDelta: ClosedRange<Int>? = nil) -> ScrollStitchAppendResult {
        guard let previous else { return append(frame: frame) }
        guard !isHeightLimitReached else { return .heightLimitReached }
        let height = frame.height
        guard frame.width == frameWidth, height == frameHeight, let colorSpace,
              let pixels = Self.rgbaPixels(of: frame, colorSpace: colorSpace)
        else { return .invalidFrame }
        let current = signatures(of: pixels)
        let matched = stitch(pixels, current: current, after: previous, window: expectedDelta)
        guard matched == .noOverlap || matched == .ambiguousOverlap else { return matched }

        let header = stickyHeaderRows ?? 0
        let footer = stickyFooterRows ?? 0
        let added = height - header - footer
        guard added > 0, stitchedHeight + added <= config.maxOutputHeight else {
            isHeightLimitReached = added > 0
            return added > 0 ? .heightLimitReached : matched
        }
        let rowBytes = frameWidth * 4
        strip.reserveCapacity(config.maxOutputHeight * rowBytes)
        strip.removeLast(footer * rowBytes)
        gaps.append(stitchedHeight)
        pixels.withUnsafeBufferPointer { source in
            strip.append(contentsOf: UnsafeBufferPointer(rebasing: source[(header * rowBytes)...]))
        }
        stickyHeaderRows = header
        stickyFooterRows = footer
        self.previous = current
        lastDelta = nil
        consecutiveMisses = 0
        return .appended(newRows: added)
    }

    /// Matches `current` against `previous` and, on a clear scroll, adds the new rows.
    private mutating func stitch(
        _ pixels: [UInt8], current: ScrollRowSignatures, after previous: ScrollRowSignatures,
        window: ClosedRange<Int>?
    ) -> ScrollStitchAppendResult {
        let height = frameHeight
        // Skip the sticky rows the last pair found; if that fails (a bar went away), compare everything.
        var overlap = previous.overlap(
            with: current,
            top: stickyHeaderRows ?? 0,
            bottom: height - (stickyFooterRows ?? 0),
            window: window,
            startAt: lastDelta,
            config: config
        )
        if (stickyHeaderRows ?? 0) + (stickyFooterRows ?? 0) > 0, !overlap.isDelta {
            overlap = previous.overlap(
                with: current, top: 0, bottom: height, window: window, startAt: lastDelta, config: config
            )
        }
        let delta: Int
        switch overlap {
        case .ambiguous:
            consecutiveMisses += 1
            return .ambiguousOverlap
        case .none:
            consecutiveMisses += 1
            return .noOverlap
        case .delta(0):
            consecutiveMisses = 0
            return .skippedNoScroll
        case .delta(let found): delta = found
        }
        guard stitchedHeight + delta <= config.maxOutputHeight else {
            isHeightLimitReached = true
            return .heightLimitReached
        }

        // Swap the previous frame's footer rows for this frame's rows from the same page position on:
        // the new content plus this frame's footer.
        let sticky = previous.stickyRows(with: current, delta: delta)
        let rowBytes = frameWidth * 4
        // No-op while the strip owns its reserved buffer; after `result()` shared it, this makes the
        // one copy straight into the full reservation instead of a doubling chain.
        strip.reserveCapacity(config.maxOutputHeight * rowBytes)
        strip.removeLast(sticky.footer * rowBytes)
        pixels.withUnsafeBufferPointer { source in
            strip.append(contentsOf: UnsafeBufferPointer(rebasing: source[((height - sticky.footer - delta) * rowBytes)...]))
        }
        stickyHeaderRows = sticky.header
        stickyFooterRows = sticky.footer
        lastDelta = delta
        consecutiveMisses = 0
        self.previous = current
        return .appended(newRows: delta)
    }

    /// The stitched image so far, or `nil` before the first frame. The image reads the stitcher's
    /// bytes in place (no copy). Appending after this copies the strip once (into the full
    /// reservation), so call it when the capture ends, not for every live preview update.
    func result() -> CGImage? {
        guard frameWidth > 0, let colorSpace else { return nil }
        let storage = Unmanaged.passRetained(StripStorage(bytes: strip)).toOpaque()
        var callbacks = CGDataProviderDirectCallbacks(
            version: 0,
            getBytePointer: nil,
            releaseBytePointer: nil,
            getBytesAtPosition: { info, buffer, position, count in
                let storage = Unmanaged<StripStorage>.fromOpaque(info!).takeUnretainedValue()
                return storage.bytes.withUnsafeBytes { source in
                    let start = min(Int(position), source.count)
                    let length = min(count, source.count - start)
                    buffer.copyMemory(from: source.baseAddress! + start, byteCount: length)
                    return length
                }
            },
            releaseInfo: { info in Unmanaged<StripStorage>.fromOpaque(info!).release() }
        )
        guard let provider = CGDataProvider(directInfo: storage, size: off_t(strip.count), callbacks: &callbacks) else {
            Unmanaged<StripStorage>.fromOpaque(storage).release()
            return nil
        }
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

/// Immutable bytes shared with a `CGImage` from `ScrollStitcher.result()`.
private nonisolated final class StripStorage: Sendable {
    let bytes: [UInt8]

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }
}
