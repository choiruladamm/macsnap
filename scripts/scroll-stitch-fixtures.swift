import CoreGraphics
import CoreText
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

enum ScrollFixtureTextKind {
    /// Mail-style list: icon, two-word title, three-word grey subtitle, separator.
    case list
    /// List rows that only differ in a short time label.
    case shortLabelList
    /// Chat bubbles left and right.
    case chat
    /// Monospaced code with line numbers, indentation, braces and blank lines.
    case code
}

private let scrollFixtureWords = (
    "report quarterly budget meeting schedule north east level site manager delivery invoice "
    + "project timeline update review notes summary customer account settings profile window table column "
    + "the and of to in for with on at by from about after before during between under over again further "
    + "return value index count result config frame height width offset total order supplier week month"
).split(separator: " ").map(String.init)

/// A page of real CoreText-rendered text, laid out like a list, a chat or a code editor.
func makeScrollFixtureTextPage(width: Int, height: Int, scale: CGFloat, kind: ScrollFixtureTextKind, seed: UInt64) -> CGImage {
    let context = scrollFixtureContext(width: width, height: height)
    context.setBlendMode(.normal)
    context.setShouldAntialias(true)
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    var rng = ScrollFixtureRandom(state: seed)
    func word() -> String { scrollFixtureWords[Int.random(in: 0..<scrollFixtureWords.count, using: &rng)] }
    let font = CTFontCreateWithName((kind == .code ? "Menlo" : "Helvetica") as CFString, 13 * scale, nil)
    func draw(_ text: String, x: CGFloat, top: CGFloat, gray: CGFloat = 0.1) {
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(srgbRed: gray, green: gray, blue: gray, alpha: 1),
        ])
        context.textPosition = CGPoint(x: x, y: CGFloat(height) - top)
        CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
    }
    func fill(_ x: CGFloat, _ top: CGFloat, _ w: CGFloat, _ h: CGFloat, _ gray: CGFloat) {
        context.setFillColor(CGColor(srgbRed: gray, green: gray, blue: gray, alpha: 1))
        context.fill(CGRect(x: x, y: CGFloat(height) - top - h, width: w, height: h))
    }
    let lineHeight = 18 * scale
    var y = 20 * scale
    var lineNumber = 1
    while y < CGFloat(height) - 20 * scale {
        switch kind {
        case .list, .shortLabelList:
            fill(16 * scale, y + 8 * scale, 28 * scale, 28 * scale, 0.55)
            if kind == .list {
                draw(word().capitalized + " " + word(), x: 56 * scale, top: y + 20 * scale)
                draw(word() + " " + word() + " " + word(), x: 56 * scale, top: y + 36 * scale, gray: 0.5)
            } else {
                draw("Site Manager", x: 56 * scale, top: y + 20 * scale)
                draw("Weekly delivery report for level 2 east side", x: 56 * scale, top: y + 36 * scale, gray: 0.5)
                let time = String(format: "%d:%02d", Int.random(in: 1...12, using: &rng), Int.random(in: 0..<60, using: &rng))
                draw(time, x: CGFloat(width) - 60 * scale, top: y + 20 * scale, gray: 0.5)
            }
            fill(56 * scale, y + 43 * scale, CGFloat(width) - 56 * scale, 1, 0.85)
            y += 44 * scale
        case .chat:
            let right = Bool.random(using: &rng)
            let lines = Int.random(in: 1...3, using: &rng)
            let bubbleWidth = CGFloat(Int.random(in: 200..<500, using: &rng)) * scale
            let x = right ? CGFloat(width) - bubbleWidth - 20 * scale : 20 * scale
            fill(x, y, bubbleWidth, CGFloat(lines) * lineHeight + 12 * scale, right ? 0.8 : 0.93)
            for line in 0..<lines {
                var text = ""
                while CGFloat(text.count) * 7 * scale < bubbleWidth - 30 * scale { text += word() + " " }
                draw(text, x: x + 10 * scale, top: y + 6 * scale + CGFloat(line + 1) * lineHeight - 4 * scale)
            }
            y += CGFloat(lines) * lineHeight + 24 * scale
        case .code:
            let indent = CGFloat(Int.random(in: 0..<4, using: &rng)) * 28 * scale
            let kindRoll = Int.random(in: 0..<10, using: &rng)
            let text = kindRoll < 2 ? "}" : kindRoll == 2 ? "" : kindRoll == 3 ? "return result"
                : "let \(word()) = \(word())(\(word()))"
            draw(String(format: "%4d", lineNumber), x: 8 * scale, top: y + 13 * scale, gray: 0.6)
            draw(text, x: 60 * scale + indent, top: y + 13 * scale)
            lineNumber += 1
            y += lineHeight
        }
    }
    return context.makeImage()!
}

/// A settings-style page: short labels on the left, toggles on the right, separators and group
/// headers, light or dark. Uses its own small LCG so seeds reproduce exact layouts.
func makeScrollFixtureSettingsPage(width: Int, height: Int, scale: CGFloat, dark: Bool, seed: UInt64) -> CGImage {
    struct LCG {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
    }
    let vocabulary = ("invoice delivery north east level site manager weekly report budget review schedule meeting customer account "
        + "profile settings window table column notes summary update timeline project quarterly status pending approved draft archive "
        + "shipment warehouse order payment refund ticket support billing contract supplier inventory").split(separator: " ").map(String.init)
    let background: CGFloat = dark ? 0.12 : 1
    let foreground: CGFloat = dark ? 0.92 : 0.1
    let secondary: CGFloat = dark ? 0.6 : 0.5
    let separator: CGFloat = dark ? 0.2 : 0.88
    let context = scrollFixtureContext(width: width, height: height)
    context.setBlendMode(.normal)
    context.setShouldAntialias(true)
    func gray(_ value: CGFloat) -> CGColor { CGColor(srgbRed: value, green: value, blue: value, alpha: 1) }
    context.setFillColor(gray(background))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    var rng = LCG(state: seed)
    let font = CTFontCreateWithName("Helvetica" as CFString, 13 * scale, nil)
    let small = CTFontCreateWithName("Helvetica" as CFString, 11 * scale, nil)
    func text(_ string: String, x: CGFloat, top: CGFloat, color: CGFloat, font: CTFont) {
        let attributed = NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): gray(color),
        ])
        context.textPosition = CGPoint(x: x, y: CGFloat(height) - top)
        CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
    }
    func rect(_ x: CGFloat, _ top: CGFloat, _ w: CGFloat, _ h: CGFloat, _ value: CGFloat) {
        context.setFillColor(gray(value))
        context.fill(CGRect(x: x, y: CGFloat(height) - top - h, width: w, height: h))
    }
    let x0 = 20 * scale
    let right = CGFloat(width)
    var y = 16 * scale
    while y < CGFloat(height) - 80 * scale {
        if rng.next(6) == 0 {
            y += 28 * scale
            text(vocabulary[rng.next(vocabulary.count)].uppercased(), x: x0, top: y + 12 * scale, color: secondary, font: small)
            y += 18 * scale
        }
        text(vocabulary[rng.next(vocabulary.count)].capitalized, x: x0 + 8 * scale, top: y + 20 * scale, color: foreground, font: font)
        let on = rng.next(2) == 0
        rect(right - 80 * scale, y + 8 * scale, 40 * scale, 20 * scale, on ? 0.45 : separator)
        rect(on ? right - 60 * scale : right - 78 * scale, y + 10 * scale, 16 * scale, 16 * scale, 0.97)
        rect(x0, y + 35 * scale, right - x0 - 20 * scale, 1, separator)
        y += 36 * scale
    }
    return context.makeImage()!
}

/// Pages built from repeating blocks, where a delta one block off fits almost as well as the true one.
enum ScrollFixtureRepeatKind {
    /// Form sections with identical fields; only the section number differs ("Contact 3").
    case form(fieldsPerSection: Int)
    /// The same with section names (eight, then numbered: "Site manager 2").
    case titledForm(fieldsPerSection: Int)
    /// Month grids: the same weekday header and 6-week grid every month.
    case calendar
    /// Chat with short replies ("ok", "thanks") and avatars.
    case chat
    /// A grid of 3 gradient photo tiles per row.
    case photos
    /// A vertical rule with dots and timestamps only.
    case timeline
}

/// Draws `kind` at `scale` (1 or 2); same generator and vocabulary as the round-4 review harness.
func makeScrollFixtureRepeatPage(
    _ kind: ScrollFixtureRepeatKind, width: Int, height: Int, scale s: CGFloat, seed: UInt64, dark: Bool = false
) -> CGImage {
    struct LCG {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
    }
    let words = "invoice delivery north east level site manager weekly report budget review schedule meeting customer account notes summary update project status pending approved draft shipment order payment"
        .split(separator: " ").map(String.init)
    func gray(_ v: CGFloat) -> CGColor { CGColor(srgbRed: v, green: v, blue: v, alpha: 1) }
    func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: 1) }
    let c = scrollFixtureContext(width: width, height: height)
    c.setBlendMode(.normal)
    c.setShouldAntialias(true)
    let W = CGFloat(width), H = CGFloat(height)
    func rect(_ x: CGFloat, _ top: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: CGColor) {
        c.setFillColor(color)
        c.fill(CGRect(x: x, y: H - top - h, width: w, height: h))
    }
    func stroke(_ x: CGFloat, _ top: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: CGColor) {
        c.setStrokeColor(color)
        c.setLineWidth(s)
        c.stroke(CGRect(x: x, y: H - top - h, width: w, height: h))
    }
    func circle(_ cx: CGFloat, _ ctop: CGFloat, _ r: CGFloat, _ color: CGColor) {
        c.setFillColor(color)
        c.fillEllipse(in: CGRect(x: cx - r, y: H - ctop - r, width: 2 * r, height: 2 * r))
    }
    func text(_ string: String, _ x: CGFloat, _ baseline: CGFloat, _ color: CGColor, size: CGFloat = 13) {
        let font = CTFontCreateWithName("Helvetica" as CFString, size * s, nil)
        let attributed = NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ])
        c.textPosition = CGPoint(x: x, y: H - baseline)
        CTLineDraw(CTLineCreateWithAttributedString(attributed), c)
    }
    let fg = gray(dark ? 0.9 : 0.1), sub = gray(dark ? 0.6 : 0.5), sep = gray(dark ? 0.22 : 0.88)
    rect(0, 0, W, H, gray(dark ? 0.12 : 1))
    var r = LCG(state: seed)
    var y: CGFloat = 20 * s
    let months = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
    let titles = ["Primary contact", "Site manager", "Billing address", "Delivery address", "Emergency contact", "Project lead", "Accounts payable", "Warehouse"]
    var month = 0, firstDay = 3, section = 1
    while y < H - 160 * s {
        switch kind {
        case .calendar:
            text("\(months[month % 12]) \(2027 + month / 12)", 20 * s, y + 24 * s, fg, size: 20)
            y += 40 * s
            let cw = (W - 80 * s) / 7
            for (i, d) in ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"].enumerated() {
                text(d, 20 * s + CGFloat(i) * cw + 6 * s, y + 14 * s, sub, size: 11)
            }
            y += 22 * s
            let days = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month % 12]
            for week in 0..<6 {
                for column in 0..<7 {
                    let day = week * 7 + column - firstDay + 1
                    let x = 20 * s + CGFloat(column) * cw
                    stroke(x, y, cw, 90 * s, sep)
                    if day >= 1 && day <= days {
                        text("\(day)", x + 6 * s, y + 16 * s, fg, size: 12)
                        if r.next(6) == 0 {
                            rect(x + 4 * s, y + 30 * s, cw - 8 * s, 16 * s, rgb(0.3, 0.55, 0.9))
                            text(words[r.next(words.count)], x + 8 * s, y + 42 * s, gray(1), size: 10)
                        }
                    }
                }
                y += 90 * s
            }
            firstDay = (firstDay + days) % 7
            month += 1
            y += 30 * s
        case .form(let fields), .titledForm(let fields):
            if case .titledForm = kind {
                // Past the eighth section a number keeps the page from repeating exactly (which no
                // matcher could tell apart without the expected delta).
                let round = (section - 1) / titles.count
                text(titles[(section - 1) % titles.count] + (round > 0 ? " \(round + 1)" : ""), 24 * s, y + 24 * s, fg, size: 18)
            } else {
                text("Contact \(section)", 24 * s, y + 24 * s, fg, size: 18)
            }
            y += 44 * s
            for label in ["Full name", "Email", "Phone", "Company", "Role"].prefix(fields) {
                text(label, 24 * s, y + 14 * s, sub, size: 12)
                rect(24 * s, y + 22 * s, W * 0.6, 32 * s, gray(dark ? 0.18 : 0.98))
                stroke(24 * s, y + 22 * s, W * 0.6, 32 * s, sep)
                y += 70 * s
            }
            rect(24 * s, y + 10 * s, W - 48 * s, s, sep)
            y += 30 * s
            section += 1
        case .photos:
            let tileWidth = (W - 80 * s) / 3, tileHeight = tileWidth * 0.75
            for i in 0..<3 {
                let a = CGFloat(r.next(100)) / 100, b = CGFloat(r.next(100)) / 100, cc = CGFloat(r.next(100)) / 100
                let gradient = CGGradient(
                    colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: [rgb(a, b, cc), rgb(cc, a, b)] as CFArray, locations: nil
                )!
                let x = 20 * s + CGFloat(i) * (tileWidth + 20 * s)
                c.saveGState()
                c.clip(to: CGRect(x: x, y: H - y - tileHeight, width: tileWidth, height: tileHeight))
                c.drawLinearGradient(gradient, start: CGPoint(x: x, y: H - y), end: CGPoint(x: x + tileWidth, y: H - y - tileHeight), options: [])
                c.restoreGState()
            }
            y += tileHeight + 20 * s
        case .timeline:
            rect(60 * s, y, 2 * s, 64 * s, sep)
            circle(61 * s, y + 20 * s, 5 * s, sub)
            text(String(format: "%02d:%02d", 8 + r.next(10), r.next(60)), 80 * s, y + 25 * s, fg, size: 13)
            y += 64 * s
        case .chat:
            let mine = r.next(2) == 0
            let message = ["ok", "thanks", "sure", "ok!", "yes", "on it", "done", "thanks!", "see you", "noted"][r.next(10)]
            let bubbleWidth = CGFloat(message.count) * 8 * s + 28 * s
            if mine {
                rect(W - 60 * s - bubbleWidth, y, bubbleWidth, 34 * s, rgb(0.2, 0.5, 1))
                text(message, W - 60 * s - bubbleWidth + 14 * s, y + 22 * s, gray(1))
            } else {
                circle(36 * s, y + 17 * s, 14 * s, rgb(0.6, 0.4, 0.3))
                rect(60 * s, y, bubbleWidth, 34 * s, gray(dark ? 0.25 : 0.92))
                text(message, 74 * s, y + 22 * s, fg)
            }
            if r.next(5) == 0 {
                _ = r.next(50)
                y += 30 * s
            }
            y += 46 * s
        }
    }
    return c.makeImage()!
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

/// Pages whose chrome floats over the content: smooth gradient pictures under translucent headers, a
/// floating action button, a fixed sidebar holding text.
enum ScrollFixtureChromeKind {
    /// Gradient thumbnails in a grid under a translucent 48 px header.
    case photoGrid
    /// Dark posts with gradient images under a translucent 56 px header and a floating action button.
    case darkFeed
    /// Prose and code beside a 230 px fixed sidebar of links, under a 52 px top bar.
    case docsSidebar
}

/// The scrolling page for `kind`, drawn at 1x.
func makeScrollFixtureChromePage(_ kind: ScrollFixtureChromeKind, width: Int, height: Int, seed: UInt64) -> CGImage {
    var rng = ScrollFixtureRandom(state: seed)
    let c = scrollFixtureContext(width: width, height: height)
    c.setBlendMode(.normal)
    let W = CGFloat(width), H = CGFloat(height)
    func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }
    func rect(_ x: CGFloat, _ top: CGFloat, _ w: CGFloat, _ h: CGFloat, _ fill: CGColor) {
        c.setFillColor(fill)
        c.fill(CGRect(x: x, y: H - top - h, width: w, height: h))
    }
    func gradient(_ x: CGFloat, _ top: CGFloat, _ w: CGFloat, _ h: CGFloat, _ from: CGColor, _ to: CGColor, vertical: Bool) {
        let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [from, to] as CFArray, locations: [0, 1])!
        c.saveGState()
        c.clip(to: CGRect(x: x, y: H - top - h, width: w, height: h))
        let start = CGPoint(x: x, y: H - top), end = vertical ? CGPoint(x: x, y: H - top - h) : CGPoint(x: x + w, y: H - top - h)
        c.drawLinearGradient(g, start: start, end: end, options: [])
        c.restoreGState()
    }
    /// A line of word-shaped blocks (text without fonts), `size` px tall.
    func words(_ x: CGFloat, _ top: CGFloat, _ maxWidth: CGFloat, _ size: CGFloat, _ fill: CGColor) {
        var cursor = x
        while cursor < x + maxWidth {
            let word = CGFloat(Int.random(in: 3...11, using: &rng)) * size * 0.5
            guard cursor + word <= x + maxWidth else { break }
            var glyph = cursor
            while glyph < cursor + word {
                let glyphWidth = CGFloat(Int.random(in: 2...5, using: &rng))
                let glyphHeight = CGFloat(Int.random(in: Int(size / 2)...Int(size), using: &rng))
                rect(glyph, top + size - glyphHeight, glyphWidth, glyphHeight, fill)
                glyph += glyphWidth + 1
            }
            cursor += word + size * 0.4
        }
    }
    let palette = [0x3B82F6, 0xEF4444, 0x10B981, 0xF59E0B, 0x8B5CF6, 0xEC4899, 0x14B8A6, 0xF97316, 0x6366F1, 0x84CC16]
    func pick() -> CGColor { color(palette[Int.random(in: 0..<palette.count, using: &rng)]) }
    switch kind {
    case .photoGrid:
        rect(0, 0, W, H, color(0xFFFFFF))
        let tile: CGFloat = 200, gap: CGFloat = 16
        let columns = Int((W - 32) / (tile + gap))
        var y: CGFloat = 60, row = 0
        while y < H - tile - 40 {
            if row % 5 == 0 {
                words(24, y + 8, 160, 18, color(0x111827))
                y += 40
            }
            for column in 0..<columns {
                let x = 24 + CGFloat(column) * (tile + gap)
                gradient(x, y, tile, tile, pick(), pick(), vertical: Bool.random(using: &rng))
                words(x, y + tile + 4, 90, 11, color(0x6B7280))
            }
            y += tile + 30
            row += 1
        }
    case .darkFeed:
        rect(0, 0, W, H, color(0x121212))
        let x0 = max(20, (W - 640) / 2), contentWidth = min(640, W - 40)
        var y: CGFloat = 72
        while y < H - 500 {
            let lines = Int.random(in: 1...5, using: &rng)
            let image = Int.random(in: 0..<3, using: &rng)
            let imageHeight = CGFloat(Int.random(in: 180...360, using: &rng))
            let postHeight = 64 + CGFloat(lines) * 21 + (image > 0 ? imageHeight + 12 : 0) + 40
            c.setFillColor(pick())
            c.fillEllipse(in: CGRect(x: x0 + 2, y: H - y - 50, width: 40, height: 40))
            words(x0 + 54, y + 14, 140, 15, color(0xF3F4F6))
            words(x0 + 54, y + 34, 120, 13, color(0x9CA3AF))
            var lineTop = y + 64
            for _ in 0..<lines {
                words(x0 + 54, lineTop, contentWidth - 60, 15, color(0xE5E7EB))
                lineTop += 21
            }
            if image > 0 {
                gradient(x0 + 54, lineTop + 6, contentWidth - 54, imageHeight, pick(), pick(), vertical: image == 1)
                lineTop += imageHeight + 12
            }
            words(x0 + 54, lineTop + 10, 160, 13, color(0x9CA3AF))
            rect(x0, y + postHeight - 1, contentWidth, 1, color(0x2A2A2A))
            y += postHeight
        }
    case .docsSidebar:
        rect(0, 0, W, H, color(0xFFFFFF))
        let x0: CGFloat = 260, contentWidth = W - 320
        var y: CGFloat = 80
        while y < H - 400 {
            switch Int.random(in: 0..<10, using: &rng) {
            case 0:
                words(x0, y, contentWidth / 2, 24, color(0x111827))
                y += 48
            case 1, 2:
                let lines = Int.random(in: 3...12, using: &rng)
                let blockHeight = CGFloat(lines) * 20 + 24
                rect(x0, y, contentWidth, blockHeight, color(0x1E1E2E))
                for line in 0..<lines {
                    words(x0 + 12, y + 12 + CGFloat(line) * 20, 16, 12, color(0x6B7280))
                    words(x0 + 44, y + 12 + CGFloat(line) * 20, contentWidth * 0.7, 13, color(0xCDD6F4))
                }
                y += blockHeight + 20
            default:
                for _ in 0..<Int.random(in: 2...7, using: &rng) {
                    words(x0, y, contentWidth, 15, color(0x374151))
                    y += 24
                }
                y += 14
            }
        }
    }
    return c.makeImage()!
}

/// The chrome `kind` floats over a `width` × `frameHeight` screen, transparent elsewhere.
func makeScrollFixtureChromeOverlay(_ kind: ScrollFixtureChromeKind, width: Int, frameHeight: Int, seed: UInt64 = 5) -> CGImage {
    var rng = ScrollFixtureRandom(state: seed)
    let c = scrollFixtureContext(width: width, height: frameHeight)
    c.setBlendMode(.normal)
    let W = CGFloat(width), H = CGFloat(frameHeight)
    func rect(_ x: CGFloat, _ top: CGFloat, _ w: CGFloat, _ h: CGFloat, _ gray: CGFloat, _ alpha: CGFloat = 1) {
        c.setFillColor(CGColor(srgbRed: gray, green: gray, blue: gray, alpha: alpha))
        c.fill(CGRect(x: x, y: H - top - h, width: w, height: h))
    }
    func label(_ x: CGFloat, _ top: CGFloat, _ width: CGFloat, _ size: CGFloat, _ gray: CGFloat) {
        var glyph = x
        while glyph < x + width {
            let glyphHeight = CGFloat(Int.random(in: Int(size / 2)...Int(size), using: &rng))
            rect(glyph, top + size - glyphHeight, 3, glyphHeight, gray)
            glyph += Int.random(in: 0..<5, using: &rng) == 0 ? 9 : 4
        }
    }
    switch kind {
    case .photoGrid:
        rect(0, 0, W, 48, 1, 0.92)
        label(20, 14, 60, 17, 0.07)
    case .darkFeed:
        rect(0, 0, W, 56, 0.118, 0.86)
        label(24, 18, 50, 18, 1)
        c.setFillColor(CGColor(srgbRed: 0.11, green: 0.61, blue: 0.94, alpha: 1))
        c.fillEllipse(in: CGRect(x: W - 98, y: 42, width: 56, height: 56))
        rect(W - 72, H - 84, 4, 24, 1)
        rect(W - 82, H - 74, 24, 4, 1)
    case .docsSidebar:
        rect(0, 0, W, 52, 0.976)
        rect(0, 51, W, 1, 0.9)
        label(20, 16, 120, 17, 0.07)
        label(W - 260, 18, 70, 13, 0.6)
        rect(0, 52, 230, H - 52, 0.953)
        var top: CGFloat = 70
        while top < H - 20 {
            label(20, top, CGFloat(Int.random(in: 50...170, using: &rng)), 13, 0.3)
            top += 28
        }
    }
    return c.makeImage()!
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
    /// A pointer resting at this screen y highlights the page row under it (rows of `hoverRowHeight`).
    var hoverScreenY: Int?
    var hoverRowHeight = 112
    /// A progress bar fixed at this screen y, filling up with each frame's `tick`.
    var progressScreenY: Int?
    /// Screen-sized chrome drawn over everything (a translucent header, a fixed sidebar, a floating button).
    var fixedOverlay: CGImage?

    var contentHeight: Int { frameHeight - (header?.height ?? 0) - (footer?.height ?? 0) }

    func frame(at offset: Int, caretVisible: Bool = false, tick: Int = 0) -> CGImage {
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
        if let hoverScreenY {
            let rowTop = (offset + hoverScreenY - contentTop) / hoverRowHeight * hoverRowHeight - offset + contentTop
            context.setFillColor(CGColor(srgbRed: 0.2, green: 0.4, blue: 1, alpha: 0.12))
            context.fill(CGRect(x: 0, y: frameHeight - rowTop - hoverRowHeight, width: width, height: hoverRowHeight))
        }
        if let progressScreenY {
            let barWidth = width - width / 18
            context.setFillColor(CGColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1))
            context.fill(CGRect(x: width / 36, y: frameHeight - progressScreenY - 12, width: barWidth, height: 12))
            context.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 1, alpha: 1))
            context.fill(CGRect(x: width / 36, y: frameHeight - progressScreenY - 12, width: barWidth * (tick % 50) / 50, height: 12))
        }
        if let fixedOverlay {
            context.draw(fixedOverlay, in: CGRect(x: 0, y: 0, width: width, height: frameHeight))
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
/// The expected-delta window a UI would pass: the true scroll ± 15% (at least ± 2 px).
func scrollFixtureHint(_ delta: Int) -> ClosedRange<Int> {
    let tolerance = max(2, delta * 15 / 100)
    return max(0, delta - tolerance)...(delta + tolerance)
}

/// `hinted` passes each frame's expected delta, as the capture UI does; without it the stitcher
/// searches every delta (the fallback).
func measureScrollStitch30Frames(sparse: Bool, hinted: Bool = true) -> ScrollStitchTiming {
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
    var lastStitched = 0
    for offset in offsets {
        autoreleasepool {
            let frame = scene.frame(at: offset)
            let hint = hinted ? scrollFixtureHint(offset - lastStitched) : nil
            var result = ScrollStitchAppendResult.invalidFrame
            elapsed += clock.measure { result = stitcher.append(frame: frame, expectedDelta: hint) }
            if case .appended = result { lastStitched = offset } else { appendedAll = false }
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
