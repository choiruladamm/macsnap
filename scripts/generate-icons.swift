#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Generates MacSnap's original asset catalog icons:
// - AppIcon.appiconset (all required macOS 16..1024 px PNGs)
// - MenuBarIcon.imageset (18 pt monochrome template @1x and @2x PNGs)
//
// Run from repository root:
//   swift scripts/generate-icons.swift

struct AppIconSlot {
    let size: Int
    let scale: Int

    var pixels: Int { size * scale }
    var filename: String {
        scale == 1 ? "icon_\(size)x\(size).png" : "icon_\(size)x\(size)@\(scale)x.png"
    }
}

let appIconSlots: [AppIconSlot] = [
    AppIconSlot(size: 16, scale: 1),
    AppIconSlot(size: 16, scale: 2),
    AppIconSlot(size: 32, scale: 1),
    AppIconSlot(size: 32, scale: 2),
    AppIconSlot(size: 128, scale: 1),
    AppIconSlot(size: 128, scale: 2),
    AppIconSlot(size: 256, scale: 1),
    AppIconSlot(size: 256, scale: 2),
    AppIconSlot(size: 512, scale: 1),
    AppIconSlot(size: 512, scale: 2),
]

func makeContext(width: Int, height: Int) -> CGContext {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fatalError("Failed to create CGContext \(width)x\(height)")
    }
    ctx.setShouldAntialias(true)
    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high
    return ctx
}

func savePNG(_ image: CGImage, to url: URL) {
    guard let destination = CGImageDestinationCreateWithURL(
        url as CFURL,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else {
        fatalError("Failed to create PNG destination at \(url.path)")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        fatalError("Failed to finalize PNG at \(url.path)")
    }
}

/// Builds a smooth continuous macOS squircle path (superellipse approximation via cubic Beziers).
func squirclePath(in rect: CGRect, cornerRatio: CGFloat = 0.225) -> CGPath {
    let path = CGMutablePath()
    let minX = rect.minX
    let maxX = rect.maxX
    let minY = rect.minY
    let maxY = rect.maxY
    let w = rect.width
    let h = rect.height
    let r = min(w, h) * cornerRatio
    // Continuous-corner curve handle factor (~1.528 for Apple icon superellipse look).
    let handle = r * 0.45

    path.move(to: CGPoint(x: minX + r, y: maxY))
    path.addLine(to: CGPoint(x: maxX - r, y: maxY))
    path.addCurve(
        to: CGPoint(x: maxX, y: maxY - r),
        control1: CGPoint(x: maxX - handle, y: maxY),
        control2: CGPoint(x: maxX, y: maxY - handle)
    )
    path.addLine(to: CGPoint(x: maxX, y: minY + r))
    path.addCurve(
        to: CGPoint(x: maxX - r, y: minY),
        control1: CGPoint(x: maxX, y: minY + handle),
        control2: CGPoint(x: maxX - handle, y: minY)
    )
    path.addLine(to: CGPoint(x: minX + r, y: minY))
    path.addCurve(
        to: CGPoint(x: minX, y: minY + r),
        control1: CGPoint(x: minX + handle, y: minY),
        control2: CGPoint(x: minX, y: minY + handle)
    )
    path.addLine(to: CGPoint(x: minX, y: maxY - r))
    path.addCurve(
        to: CGPoint(x: minX + r, y: maxY),
        control1: CGPoint(x: minX, y: maxY - handle),
        control2: CGPoint(x: minX + handle, y: maxY)
    )
    path.closeSubpath()
    return path
}

/// Draws the four MacSnap viewfinder corner brackets into `ctx`.
/// Coordinates are in CoreGraphics space (origin bottom-left).
func strokeViewfinderCorners(
    in ctx: CGContext,
    frame: CGRect,
    armLength: CGFloat,
    cornerRadius: CGFloat,
    lineWidth: CGFloat
) {
    ctx.setLineWidth(lineWidth)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    let minX = frame.minX
    let maxX = frame.maxX
    let minY = frame.minY
    let maxY = frame.maxY

    // Top-left corner
    let tl = CGMutablePath()
    tl.move(to: CGPoint(x: minX, y: maxY - armLength))
    tl.addArc(
        tangent1End: CGPoint(x: minX, y: maxY),
        tangent2End: CGPoint(x: minX + armLength, y: maxY),
        radius: cornerRadius
    )
    tl.addLine(to: CGPoint(x: minX + armLength, y: maxY))

    // Top-right corner
    let tr = CGMutablePath()
    tr.move(to: CGPoint(x: maxX - armLength, y: maxY))
    tr.addArc(
        tangent1End: CGPoint(x: maxX, y: maxY),
        tangent2End: CGPoint(x: maxX, y: maxY - armLength),
        radius: cornerRadius
    )
    tr.addLine(to: CGPoint(x: maxX, y: maxY - armLength))

    // Bottom-right corner
    let br = CGMutablePath()
    br.move(to: CGPoint(x: maxX, y: minY + armLength))
    br.addArc(
        tangent1End: CGPoint(x: maxX, y: minY),
        tangent2End: CGPoint(x: maxX - armLength, y: minY),
        radius: cornerRadius
    )
    br.addLine(to: CGPoint(x: maxX - armLength, y: minY))

    // Bottom-left corner
    let bl = CGMutablePath()
    bl.move(to: CGPoint(x: minX + armLength, y: minY))
    bl.addArc(
        tangent1End: CGPoint(x: minX, y: minY),
        tangent2End: CGPoint(x: minX, y: minY + armLength),
        radius: cornerRadius
    )
    bl.addLine(to: CGPoint(x: minX, y: minY + armLength))

    for corner in [tl, tr, br, bl] {
        ctx.addPath(corner)
        ctx.strokePath()
    }
}

/// Renders the MacSnap app icon at `pixels x pixels`.
func renderAppIcon(pixels: Int) -> CGImage {
    let size = CGFloat(pixels)
    let ctx = makeContext(width: pixels, height: pixels)
    let s = size / 1024.0
    let isSmall = pixels <= 32

    // Standard macOS icon optical grid: 824x824 centered squircle inside 1024x1024 canvas.
    let margin = (isSmall ? 64.0 : 100.0) * s
    let bodyRect = CGRect(
        x: margin,
        y: margin,
        width: size - margin * 2,
        height: size - margin * 2
    )
    let bodyPath = squirclePath(in: bodyRect)

    // Soft macOS dock elevation shadow (suppressed at tiny 16px to preserve sharpness).
    if pixels >= 32 {
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -18 * s),
            blur: 32 * s,
            color: CGColor(srgbRed: 0.04, green: 0.07, blue: 0.16, alpha: 0.34)
        )
        ctx.addPath(bodyPath)
        ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.14, blue: 0.28, alpha: 1.0))
        ctx.fillPath()
        ctx.restoreGState()
    }

    // Clip to squircle for layered background fills.
    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()

    // Deep slate-blue to luminous sapphire/teal gradient (original MacSnap palette).
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bgColors = [
        CGColor(srgbRed: 0.11, green: 0.45, blue: 0.88, alpha: 1.0), // vibrant azure top
        CGColor(srgbRed: 0.09, green: 0.24, blue: 0.56, alpha: 1.0), // rich cobalt mid
        CGColor(srgbRed: 0.07, green: 0.12, blue: 0.28, alpha: 1.0), // deep midnight slate bottom
    ] as CFArray
    let bgLocations: [CGFloat] = [0.0, 0.52, 1.0]
    if let gradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: bgLocations) {
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: bodyRect.midX, y: bodyRect.maxY),
            end: CGPoint(x: bodyRect.midX, y: bodyRect.minY),
            options: []
        )
    }

    // Subtle upper-left specular glow for optical glass depth.
    let glowColors = [
        CGColor(srgbRed: 0.48, green: 0.86, blue: 1.0, alpha: 0.34),
        CGColor(srgbRed: 0.48, green: 0.86, blue: 1.0, alpha: 0.0),
    ] as CFArray
    if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            glow,
            startCenter: CGPoint(x: bodyRect.minX + bodyRect.width * 0.28, y: bodyRect.maxY - bodyRect.height * 0.18),
            startRadius: 0,
            endCenter: CGPoint(x: bodyRect.minX + bodyRect.width * 0.28, y: bodyRect.maxY - bodyRect.height * 0.18),
            endRadius: bodyRect.width * 0.68,
            options: []
        )
    }

    // Subtle inner rim highlight.
    let innerHighlightRect = bodyRect.insetBy(dx: 3 * s, dy: 3 * s)
    let innerHighlightPath = squirclePath(in: innerHighlightRect)
    ctx.addPath(innerHighlightPath)
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22))
    ctx.setLineWidth(max(1.0, 4.0 * s))
    ctx.strokePath()

    // Central translucent capture frame backing (visible at medium/large sizes).
    let frameInset = (isSmall ? 168.0 : 186.0) * s
    let viewfinderRect = bodyRect.insetBy(dx: frameInset, dy: frameInset)

    if !isSmall {
        let glassTileRect = viewfinderRect.insetBy(dx: 46 * s, dy: 46 * s)
        let glassTilePath = CGPath(
            roundedRect: glassTileRect,
            cornerWidth: 52 * s,
            cornerHeight: 52 * s,
            transform: nil
        )
        ctx.saveGState()
        ctx.addPath(glassTilePath)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.13))
        ctx.fillPath()
        ctx.addPath(glassTilePath)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22))
        ctx.setLineWidth(3.5 * s)
        ctx.strokePath()
        ctx.restoreGState()
    }

    // Viewfinder corner brackets (optically bolder at 16px/32px).
    let bracketStroke = (isSmall ? 68.0 : 54.0) * s
    let bracketArm = (isSmall ? 148.0 : 126.0) * s
    let bracketRadius = (isSmall ? 54.0 : 50.0) * s

    ctx.saveGState()
    if !isSmall {
        ctx.setShadow(
            offset: CGSize(width: 0, height: -10 * s),
            blur: 20 * s,
            color: CGColor(srgbRed: 0.02, green: 0.06, blue: 0.16, alpha: 0.38)
        )
    }
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.98))
    strokeViewfinderCorners(
        in: ctx,
        frame: viewfinderRect,
        armLength: bracketArm,
        cornerRadius: bracketRadius,
        lineWidth: bracketStroke
    )

    // Center focal capture dot (shutter / snap point).
    let dotDiameter = (isSmall ? 156.0 : 136.0) * s
    let dotRect = CGRect(
        x: bodyRect.midX - dotDiameter / 2,
        y: bodyRect.midY - dotDiameter / 2,
        width: dotDiameter,
        height: dotDiameter
    )

    if isSmall {
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1.0))
        ctx.fillEllipse(in: dotRect)
    } else {
        // Luminous white-to-ice-cyan snap orb in the center of the viewfinder.
        let orbColors = [
            CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
            CGColor(srgbRed: 0.80, green: 0.94, blue: 1.0, alpha: 1.0),
        ] as CFArray
        ctx.saveGState()
        ctx.addEllipse(in: dotRect)
        ctx.clip()
        if let orbGradient = CGGradient(colorsSpace: colorSpace, colors: orbColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                orbGradient,
                start: CGPoint(x: dotRect.midX, y: dotRect.maxY),
                end: CGPoint(x: dotRect.midX, y: dotRect.minY),
                options: []
            )
        }
        ctx.restoreGState()
    }
    ctx.restoreGState()

    ctx.restoreGState()

    guard let image = ctx.makeImage() else {
        fatalError("Failed to make AppIcon image \(pixels)x\(pixels)")
    }
    return image
}

/// Renders the monochrome menu bar template icon (alpha mask in pure black; macOS tints automatically).
func renderMenuBarIcon(scale: Int) -> CGImage {
    let points = 18
    let pixels = points * scale
    let s = CGFloat(scale)
    let ctx = makeContext(width: pixels, height: pixels)

    let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1.0)
    ctx.setStrokeColor(black)
    ctx.setFillColor(black)

    // Viewfinder corner brackets centered in 18x18 pt canvas with 2.25 pt breathing margin.
    let inset = 2.25 * s
    let viewfinderRect = CGRect(
        x: inset,
        y: inset,
        width: CGFloat(pixels) - inset * 2,
        height: CGFloat(pixels) - inset * 2
    )

    strokeViewfinderCorners(
        in: ctx,
        frame: viewfinderRect,
        armLength: 3.9 * s,
        cornerRadius: 2.1 * s,
        lineWidth: 1.65 * s
    )

    // Crisp center focal dot matching the AppIcon mark.
    let dotDiameter = 4.2 * s
    let dotRect = CGRect(
        x: CGFloat(pixels) / 2.0 - dotDiameter / 2.0,
        y: CGFloat(pixels) / 2.0 - dotDiameter / 2.0,
        width: dotDiameter,
        height: dotDiameter
    )
    ctx.fillEllipse(in: dotRect)

    guard let image = ctx.makeImage() else {
        fatalError("Failed to make MenuBarIcon image @\(scale)x")
    }
    return image
}

func writeJSON(_ text: String, to url: URL) {
    do {
        try text.write(to: url, atomically: true, encoding: .utf8)
    } catch {
        fatalError("Failed to write \(url.path): \(error)")
    }
}

let fileManager = FileManager.default
let rootURL = URL(filePath: fileManager.currentDirectoryPath)
let xcassetsURL = rootURL.appending(path: "MacSnap/Assets.xcassets")
let appIconURL = xcassetsURL.appending(path: "AppIcon.appiconset")
let menuBarIconURL = xcassetsURL.appending(path: "MenuBarIcon.imageset")

for dir in [xcassetsURL, appIconURL, menuBarIconURL] {
    try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
}

// Root Assets.xcassets Contents.json
writeJSON("""
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
""", to: xcassetsURL.appending(path: "Contents.json"))

// Generate AppIcon PNGs + Contents.json
var appIconEntries: [String] = []
for slot in appIconSlots {
    let image = renderAppIcon(pixels: slot.pixels)
    savePNG(image, to: appIconURL.appending(path: slot.filename))
    appIconEntries.append("""
        {
          "filename" : "\(slot.filename)",
          "idiom" : "mac",
          "scale" : "\(slot.scale)x",
          "size" : "\(slot.size)x\(slot.size)"
        }
    """)
}

let appIconContents = """
{
  "images" : [
\(appIconEntries.joined(separator: ",\n"))
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
"""
writeJSON(appIconContents, to: appIconURL.appending(path: "Contents.json"))

// Generate MenuBarIcon template PNGs + Contents.json
for scale in [1, 2] {
    let filename = scale == 1 ? "MenuBarIcon.png" : "MenuBarIcon@2x.png"
    let image = renderMenuBarIcon(scale: scale)
    savePNG(image, to: menuBarIconURL.appending(path: filename))
}

let menuBarContents = """
{
  "images" : [
    {
      "filename" : "MenuBarIcon.png",
      "idiom" : "mac",
      "scale" : "1x"
    },
    {
      "filename" : "MenuBarIcon@2x.png",
      "idiom" : "mac",
      "scale" : "2x"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  },
  "properties" : {
    "template-rendering-intent" : "template"
  }
}
"""
writeJSON(menuBarContents, to: menuBarIconURL.appending(path: "Contents.json"))

print("Generated AppIcon (\(appIconSlots.count) PNGs) and MenuBarIcon (2 PNGs) in \(xcassetsURL.path)")
