import CoreGraphics
import Foundation

/// Pure coordinate transforms between AppKit global screen coordinates, CoreGraphics global display coordinates,
/// ScreenCaptureKit display-local `sourceRect`, and encoded video pixel coordinates.
///
/// Coordinate conventions:
/// - **AppKit global points** (`NSEvent.mouseLocation`, `NSScreen.frame`): origin at bottom-left of primary display, +Y up.
/// - **CoreGraphics global points** (`CGDisplayBounds`, `SCDisplay.frame`, `SCWindow.frame`, `kCGWindowBounds`):
///   origin at top-left of primary display, +Y down.
/// - **Video pixels**: origin at top-left of the encoded video frame `(0, 0)` to `(videoWidth, videoHeight)`, +Y down.
nonisolated struct RecordingCoordinateMapper: Equatable, Sendable {
    struct MappedPoint: Equatable, Sendable {
        let x: Double
        let y: Double
        let insideFrame: Bool
    }

    /// Height in points of the primary display (the screen at AppKit origin `(0, 0)`).
    let primaryDisplayHeight: Double
    /// Bounds of the recorded source (full display, selected area, or moving window) in CG global points.
    var sourceFrameCG: CGRect
    /// Encoded video width in pixels (even positive integer).
    let videoWidth: Int
    /// Encoded video height in pixels (even positive integer).
    let videoHeight: Int

    init(
        primaryDisplayHeight: Double,
        sourceFrameCG: CGRect,
        videoWidth: Int,
        videoHeight: Int
    ) {
        self.primaryDisplayHeight = primaryDisplayHeight
        self.sourceFrameCG = sourceFrameCG
        self.videoWidth = max(2, videoWidth)
        self.videoHeight = max(2, videoHeight)
    }

    /// Converts an AppKit global point (`NSEvent.mouseLocation`) into CG global display points.
    static func cgPoint(fromAppKitPoint point: CGPoint, primaryDisplayHeight: Double) -> CGPoint {
        CGPoint(x: Double(point.x), y: primaryDisplayHeight - Double(point.y))
    }

    /// Converts an AppKit global rectangle into CG global display points.
    static func cgRect(fromAppKitRect rect: CGRect, primaryDisplayHeight: Double) -> CGRect {
        let standardized = rect.standardized
        return CGRect(
            x: Double(standardized.origin.x),
            y: primaryDisplayHeight - Double(standardized.maxY),
            width: Double(standardized.width),
            height: Double(standardized.height)
        )
    }

    /// Converts a CG global rectangle into AppKit global screen points.
    static func appKitRect(fromCGRect rect: CGRect, primaryDisplayHeight: Double) -> CGRect {
        let standardized = rect.standardized
        return CGRect(
            x: Double(standardized.origin.x),
            y: primaryDisplayHeight - Double(standardized.maxY),
            width: Double(standardized.width),
            height: Double(standardized.height)
        )
    }

    /// Converts a CG global area rectangle into `SCStreamConfiguration.sourceRect` coordinates
    /// relative to the containing display's CG origin, clamped to the display bounds.
    static func displayLocalSourceRect(forAreaCG areaCG: CGRect, inDisplayFrameCG displayFrameCG: CGRect) -> CGRect {
        let clamped = areaCG.standardized.intersection(displayFrameCG.standardized)
        guard !clamped.isNull, !clamped.isEmpty else { return .zero }
        return CGRect(
            x: Double(clamped.origin.x - displayFrameCG.origin.x),
            y: Double(clamped.origin.y - displayFrameCG.origin.y),
            width: Double(clamped.width),
            height: Double(clamped.height)
        )
    }

    /// Computes even pixel dimensions (required by H.264/HEVC encoders) for a point size at `scaleFactor`.
    static func evenPixelDimensions(forPointSize size: CGSize, scaleFactor: Double) -> (width: Int, height: Int) {
        let safeScale = max(1.0, scaleFactor)
        let rawWidth = Int((Double(size.width) * safeScale).rounded())
        let rawHeight = Int((Double(size.height) * safeScale).rounded())
        let evenWidth = max(2, rawWidth & ~1)
        let evenHeight = max(2, rawHeight & ~1)
        return (evenWidth, evenHeight)
    }

    /// Computes the centered aspect-fit destination rectangle (in video pixels) where `sourceFrameCG`
    /// is rendered inside `(videoWidth, videoHeight)`.
    ///
    /// Matches ScreenCaptureKit's `scalesToFit = true` + `preservesAspectRatio = true` letterboxing
    /// when a recorded window is resized to a different aspect ratio mid-recording.
    var contentRectInVideo: CGRect {
        let sourceWidth = Double(sourceFrameCG.width)
        let sourceHeight = Double(sourceFrameCG.height)
        guard sourceWidth > 0, sourceHeight > 0 else { return .zero }

        let scale = min(Double(videoWidth) / sourceWidth, Double(videoHeight) / sourceHeight)
        let contentWidth = sourceWidth * scale
        let contentHeight = sourceHeight * scale
        let offsetX = (Double(videoWidth) - contentWidth) * 0.5
        let offsetY = (Double(videoHeight) - contentHeight) * 0.5
        return CGRect(x: offsetX, y: offsetY, width: contentWidth, height: contentHeight)
    }

    /// Maps an AppKit global mouse location (`NSEvent.mouseLocation`) into encoded video pixel coordinates.
    func mapAppKitPoint(_ appKitPoint: CGPoint) -> MappedPoint {
        let cg = Self.cgPoint(fromAppKitPoint: appKitPoint, primaryDisplayHeight: primaryDisplayHeight)
        return mapCGPoint(cg)
    }

    /// Maps a CG global rectangle into encoded video pixel coordinates (same scaling as `mapCGPoint`).
    func mapCGRect(_ rect: CGRect) -> CGRect {
        let r = rect.standardized
        let a = mapCGPoint(CGPoint(x: r.minX, y: r.minY))
        let b = mapCGPoint(CGPoint(x: r.maxX, y: r.maxY))
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }

    /// Maps a CG global point directly into encoded video pixel coordinates using centered aspect-fit scaling.
    func mapCGPoint(_ cgPoint: CGPoint) -> MappedPoint {
        let sourceWidth = Double(sourceFrameCG.width)
        let sourceHeight = Double(sourceFrameCG.height)
        guard sourceWidth > 0, sourceHeight > 0 else {
            return MappedPoint(x: 0, y: 0, insideFrame: false)
        }

        let localX = Double(cgPoint.x - sourceFrameCG.origin.x)
        let localY = Double(cgPoint.y - sourceFrameCG.origin.y)
        let scale = min(Double(videoWidth) / sourceWidth, Double(videoHeight) / sourceHeight)
        let offsetX = (Double(videoWidth) - sourceWidth * scale) * 0.5
        let offsetY = (Double(videoHeight) - sourceHeight * scale) * 0.5

        let pixelX = offsetX + localX * scale
        let pixelY = offsetY + localY * scale
        let inside = localX >= 0
            && localX <= sourceWidth
            && localY >= 0
            && localY <= sourceHeight

        return MappedPoint(x: pixelX, y: pixelY, insideFrame: inside)
    }
}
