import CoreGraphics
import Foundation

// Synthetic scrolling-capture fixtures for issue #95, shared by scripts/test-recording-core.swift
// and the optimized timing run in scripts/scroll-stitch-timing.swift. Everything is drawn in code.

struct ScrollFixtureRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

func scrollFixtureContext(width: Int, height: Int) -> CGContext {
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setShouldAntialias(false)
    context.interpolationQuality = .none
    context.setBlendMode(.copy)
    return context
}

/// A long "document": text-like lines of glyph-sized blocks plus the odd picture block, seeded.
/// Lines are only drawn where `hasContent(y)` is true, which makes blank stretches and sparse pages.
func makeScrollFixturePage(
    width: Int, height: Int, seed: UInt64, hasContent: (Int) -> Bool = { _ in true }
) -> CGImage {
    let context = scrollFixtureContext(width: width, height: height)
    var rng = ScrollFixtureRandom(state: seed)
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    // Fill in top-down coordinates; CG's origin is bottom-left.
    func fill(_ x: Int, _ top: Int, _ w: Int, _ h: Int) {
        context.fill(CGRect(x: x, y: height - top - h, width: w, height: h))
    }
    var y = 10
    while y < height - 40 {
        guard hasContent(y) else {
            y += 1
            continue
        }
        if Int.random(in: 0..<9, using: &rng) == 0 {
            let blockHeight = Int.random(in: 60...160, using: &rng)
            var stripeTop = y
            while stripeTop < min(y + blockHeight, height) {
                let stripe = Int.random(in: 2...9, using: &rng)
                context.setFillColor(CGColor(
                    srgbRed: .random(in: 0...1, using: &rng),
                    green: .random(in: 0...1, using: &rng),
                    blue: .random(in: 0...1, using: &rng),
                    alpha: 1
                ))
                fill(40, stripeTop, width / 2, stripe)
                stripeTop += stripe
            }
            y += blockHeight + 12
            continue
        }
        let lineHeight = Int.random(in: 12...22, using: &rng)
        var x = 24 + Int.random(in: 0...3, using: &rng) * 20
        while x < width - 60 {
            let wordWidth = Int.random(in: 14...90, using: &rng)
            let shade = CGFloat.random(in: 0.05...0.45, using: &rng)
            context.setFillColor(CGColor(srgbRed: shade, green: shade, blue: shade + 0.1, alpha: 1))
            var glyphX = x
            while glyphX < x + wordWidth {
                let glyphWidth = Int.random(in: 2...6, using: &rng)
                let glyphHeight = Int.random(in: 3...lineHeight, using: &rng)
                fill(glyphX, y + lineHeight - glyphHeight, glyphWidth, glyphHeight)
                glyphX += glyphWidth + 1
            }
            x += wordWidth + Int.random(in: 6...14, using: &rng)
        }
        y += lineHeight + Int.random(in: 4...12, using: &rng)
    }
    return context.makeImage()!
}

/// A list of identical 44 px rows (icon, title, subtitle, separator), like a settings or mail list.
func makeScrollFixtureListPage(width: Int, height: Int) -> CGImage {
    let context = scrollFixtureContext(width: width, height: height)
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    var top = 0
    while top < height {
        func fill(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ gray: CGFloat) {
            context.setFillColor(CGColor(srgbRed: gray, green: gray, blue: gray + 0.05, alpha: 1))
            context.fill(CGRect(x: x, y: height - top - y - h, width: w, height: h))
        }
        fill(16, 8, 28, 28, 0.55)
        fill(56, 10, 220, 10, 0.15)
        fill(56, 25, 360, 7, 0.5)
        fill(56, 43, width - 56, 1, 0.85)
        top += 44
    }
    return context.makeImage()!
}

func makeScrollFixtureBar(width: Int, height: Int, hue: CGFloat) -> CGImage {
    let context = scrollFixtureContext(width: width, height: height)
    context.setFillColor(CGColor(srgbRed: hue, green: 0.35, blue: 0.6, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    for index in 0..<6 {
        context.fill(CGRect(x: 30 + index * 110, y: height / 3, width: 70 + index * 7, height: height / 3))
    }
    return context.makeImage()!
}

/// What the screen shows with `page` scrolled to an offset.
struct ScrollFixtureScene {
    let page: CGImage
    let frameHeight: Int
    /// Opaque bars laid out above / below the scrolling area.
    var header: CGImage?
    var footer: CGImage?
    /// A bar drawn over the top of the scrolling area (translucent or appearing mid-scroll).
    var overlayHeader: CGImage?
    var overlayAlpha: CGFloat = 1
    var overlayFromOffset = 0
    /// macOS overlay scrollbar thumb at the right edge, moving with the scroll position.
    var scrollbar = false
    /// A text caret in the page (x, page y, height), shown when a frame asks for it.
    var caret: (x: Int, pageY: Int, height: Int)?
    /// Render frames as float16 extended linear sRGB (like an HDR capture).
    var float16 = false

    var contentHeight: Int { frameHeight - (header?.height ?? 0) - (footer?.height ?? 0) }

    func frame(at offset: Int, caretVisible: Bool = false) -> CGImage {
        let width = page.width
        let context: CGContext
        if float16 {
            context = CGContext(
                data: nil,
                width: width,
                height: frameHeight,
                bitsPerComponent: 16,
                bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    | CGBitmapInfo.floatComponents.rawValue
                    | CGBitmapInfo.byteOrder16Little.rawValue
            )!
            context.setShouldAntialias(false)
            context.interpolationQuality = .none
        } else {
            context = scrollFixtureContext(width: width, height: frameHeight)
        }
        let footerHeight = footer?.height ?? 0
        let window = page.cropping(to: CGRect(x: 0, y: offset, width: width, height: contentHeight))!
        context.draw(window, in: CGRect(x: 0, y: footerHeight, width: width, height: contentHeight))
        if let footer {
            context.draw(footer, in: CGRect(x: 0, y: 0, width: width, height: footerHeight))
        }
        if let header {
            context.draw(header, in: CGRect(x: 0, y: frameHeight - header.height, width: width, height: header.height))
        }
        let contentTop = header?.height ?? 0
        context.setBlendMode(.normal)
        if let caret, caretVisible {
            let top = caret.pageY - offset + contentTop
            context.setFillColor(CGColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1))
            context.fill(CGRect(x: caret.x, y: frameHeight - top - caret.height, width: 2, height: caret.height))
        }
        if scrollbar {
            let travel = page.height - contentHeight
            let thumb = max(40, contentHeight * contentHeight / page.height)
            let top = contentTop + (contentHeight - thumb) * offset / max(1, travel)
            context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45))
            context.fill(CGRect(x: width - 11, y: frameHeight - top - thumb, width: 8, height: thumb))
        }
        if let overlayHeader, offset >= overlayFromOffset {
            context.setAlpha(overlayAlpha)
            context.draw(overlayHeader, in: CGRect(
                x: 0, y: frameHeight - contentTop - overlayHeader.height, width: width, height: overlayHeader.height
            ))
        }
        return context.makeImage()!
    }
}

func scrollFixtureRGBA(_ image: CGImage) -> [UInt8] {
    let context = scrollFixtureContext(width: image.width, height: image.height)
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
    return Array(UnsafeBufferPointer(start: bytes, count: image.width * image.height * 4))
}

/// Scroll offsets for uneven deltas, the last one ending exactly at the page bottom.
func scrollFixtureOffsets(deltas: [Int], pageHeight: Int, contentHeight: Int) -> [Int] {
    var offsets = [0]
    var index = 0
    while offsets.last! + contentHeight < pageHeight {
        let next = offsets.last! + deltas[index % deltas.count]
        offsets.append(min(next, pageHeight - contentHeight))
        index += 1
    }
    return offsets
}

struct ScrollStitchTiming {
    let seconds: Double
    let stitchedHeight: Int
    let expectedHeight: Int
    let appendedAll: Bool
}

/// Stitches 30 frames of 1440×900 @2x (2880×1800) and times only `append` + `result()`.
/// Dense pages are text all the way down under a 120 px header and 80 px footer; sparse pages have
/// a 60 px text block every 1400 px and no bars (so every 1400-row overlap holds a block).
func measureScrollStitch30Frames(sparse: Bool) -> ScrollStitchTiming {
    let width = 2_880
    let frameHeight = 1_800
    let header = sparse ? nil : makeScrollFixtureBar(width: width, height: 120, hue: 0.3)
    let footer = sparse ? nil : makeScrollFixtureBar(width: width, height: 80, hue: 0.7)
    let deltas = sparse ? [400] : [520, 310, 745, 405, 610, 280]
    let offsets = (0..<30).map { index in (0..<index).reduce(0) { $0 + deltas[$1 % deltas.count] } }
    let contentHeight = frameHeight - (header?.height ?? 0) - (footer?.height ?? 0)
    let page = makeScrollFixturePage(
        width: width,
        height: offsets.last! + contentHeight,
        seed: sparse ? 1_400 : 2_880,
        hasContent: sparse ? { $0 % 1_400 < 60 } : { _ in true }
    )
    let scene = ScrollFixtureScene(page: page, frameHeight: frameHeight, header: header, footer: footer)
    var stitcher = ScrollStitcher()
    var elapsed = Duration.zero
    var appendedAll = true
    let clock = ContinuousClock()
    for offset in offsets {
        autoreleasepool {
            let frame = scene.frame(at: offset)
            var result = ScrollStitchAppendResult.invalidFrame
            elapsed += clock.measure { result = stitcher.append(frame: frame) }
            if case .appended = result {} else { appendedAll = false }
        }
    }
    var image: CGImage?
    elapsed += clock.measure { image = stitcher.result() }
    return ScrollStitchTiming(
        seconds: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18,
        stitchedHeight: image?.height ?? 0,
        expectedHeight: frameHeight + offsets.last!,
        appendedAll: appendedAll
    )
}
