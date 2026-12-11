import CoreGraphics
import Foundation

/// Pure selection geometry operations for the adjustable recording area overlay.
///
/// All rectangles are in display-local AppKit points (`bounds` has origin `(0, 0)`, +Y up).
nonisolated enum RecordingAreaGeometry {
    static let minimumSize = 24.0
    static let arrowNudgeStep = 1.0
    static let shiftArrowNudgeStep = 10.0

    /// Computes a clamped selection rectangle from an initial drag `origin` to `current`.
    static func rectFromDrag(
        origin: CGPoint,
        current: CGPoint,
        aspectRatio: Double?,
        in bounds: CGRect
    ) -> CGRect {
        let clampedOrigin = clampPoint(origin, to: bounds)
        let clampedCurrent = clampPoint(current, to: bounds)

        guard let ratio = validAspectRatio(aspectRatio) else {
            return CGRect(
                x: min(clampedOrigin.x, clampedCurrent.x),
                y: min(clampedOrigin.y, clampedCurrent.y),
                width: abs(clampedCurrent.x - clampedOrigin.x),
                height: abs(clampedCurrent.y - clampedOrigin.y)
            )
        }

        let dirX: Double = clampedCurrent.x >= clampedOrigin.x ? 1.0 : -1.0
        let dirY: Double = clampedCurrent.y >= clampedOrigin.y ? 1.0 : -1.0
        let maxW = dirX > 0 ? Double(bounds.maxX - clampedOrigin.x) : Double(clampedOrigin.x - bounds.minX)
        let maxH = dirY > 0 ? Double(bounds.maxY - clampedOrigin.y) : Double(clampedOrigin.y - bounds.minY)
        let limitW = max(0.0, min(maxW, maxH * ratio))

        let rawW = abs(Double(clampedCurrent.x - clampedOrigin.x))
        let rawH = abs(Double(clampedCurrent.y - clampedOrigin.y))
        let desiredW = (rawW / ratio >= rawH) ? rawW : (rawH * ratio)
        let finalW = min(desiredW, limitW)
        let finalH = finalW / ratio

        let x = dirX > 0 ? Double(clampedOrigin.x) : Double(clampedOrigin.x) - finalW
        let y = dirY > 0 ? Double(clampedOrigin.y) : Double(clampedOrigin.y) - finalH
        return CGRect(x: x, y: y, width: finalW, height: finalH)
    }

    /// Moves `rect` by `delta` while keeping its size unchanged and clamping strictly inside `bounds`.
    static func move(_ rect: CGRect, by delta: CGSize, in bounds: CGRect) -> CGRect {
        let clamped = clamp(rect, to: bounds)
        let maxX = Double(bounds.maxX) - Double(clamped.width)
        let maxY = Double(bounds.maxY) - Double(clamped.height)
        let newX = min(max(Double(clamped.origin.x) + Double(delta.width), Double(bounds.minX)), maxX)
        let newY = min(max(Double(clamped.origin.y) + Double(delta.height), Double(bounds.minY)), maxY)
        return CGRect(x: newX, y: newY, width: Double(clamped.width), height: Double(clamped.height))
    }

    /// Nudges `rect` by `(dx, dy)` points inside `bounds`, preserving size.
    static func nudge(_ rect: CGRect, dx: Double, dy: Double, in bounds: CGRect) -> CGRect {
        move(rect, by: CGSize(width: dx, height: dy), in: bounds)
    }

    /// Resizes `rect` by dragging `handle` to `point`, optionally locking `aspectRatio`,
    /// enforcing `minimumSize`, and clamping strictly inside `bounds`.
    static func resize(
        _ rect: CGRect,
        handle: RecordingAreaResizeHandle,
        to point: CGPoint,
        aspectRatio: Double?,
        in bounds: CGRect
    ) -> CGRect {
        let base = clamp(rect, to: bounds)
        let target = clampPoint(point, to: bounds)
        let minDim = min(minimumSize, min(Double(bounds.width), Double(bounds.height)))

        if let ratio = validAspectRatio(aspectRatio) {
            return resizeLocked(base, handle: handle, to: target, ratio: ratio, minDim: minDim, in: bounds)
        }
        return resizeFreeform(base, handle: handle, to: target, minDim: minDim, in: bounds)
    }

    /// Adjusts `rect` around its center to match `aspectRatio` while remaining inside `bounds`.
    static func applyAspectRatio(_ aspectRatio: Double, to rect: CGRect, in bounds: CGRect) -> CGRect {
        guard let ratio = validAspectRatio(aspectRatio) else {
            return clamp(rect, to: bounds)
        }
        let base = clamp(rect, to: bounds)
        let maxW = min(Double(bounds.width), Double(bounds.height) * ratio)
        let minDim = min(minimumSize, min(Double(bounds.width), Double(bounds.height)))
        let floorW = min(max(minDim, minDim * ratio), maxW)

        // Preserve roughly the same visual area when switching aspect presets.
        let currentArea = max(Double(base.width) * Double(base.height), floorW * (floorW / ratio))
        let idealW = (currentArea * ratio).squareRoot()
        let finalW = min(max(idealW, floorW), maxW)
        let finalH = finalW / ratio

        let centeredX = Double(base.midX) - finalW * 0.5
        let centeredY = Double(base.midY) - finalH * 0.5
        let clampedX = min(max(centeredX, Double(bounds.minX)), Double(bounds.maxX) - finalW)
        let clampedY = min(max(centeredY, Double(bounds.minY)), Double(bounds.maxY) - finalH)
        return CGRect(x: clampedX, y: clampedY, width: finalW, height: finalH)
    }

    /// Applies user-entered pixel dimensions to `rect`, enforcing even pixels, minimum size, and display bounds.
    static func applyPixelSize(
        width pixelWidth: Int,
        height pixelHeight: Int,
        to rect: CGRect,
        scaleFactor: Double,
        in bounds: CGRect
    ) -> CGRect {
        let safeScale = max(1.0, scaleFactor)
        let maxEvenW = evenFloor(Int((Double(bounds.width) * safeScale).rounded(.down)))
        let maxEvenH = evenFloor(Int((Double(bounds.height) * safeScale).rounded(.down)))
        let minEven = min(evenCeil(Int((minimumSize * safeScale).rounded(.up))), min(maxEvenW, maxEvenH))

        let targetPxW = min(max(evenNearest(pixelWidth), minEven), maxEvenW)
        let targetPxH = min(max(evenNearest(pixelHeight), minEven), maxEvenH)

        let pointW = min(Double(targetPxW) / safeScale, Double(bounds.width))
        let pointH = min(Double(targetPxH) / safeScale, Double(bounds.height))

        let base = clamp(rect, to: bounds)
        let centeredX = Double(base.midX) - pointW * 0.5
        let centeredY = Double(base.midY) - pointH * 0.5
        let clampedX = min(max(centeredX, Double(bounds.minX)), Double(bounds.maxX) - pointW)
        let clampedY = min(max(centeredY, Double(bounds.minY)), Double(bounds.maxY) - pointH)
        return CGRect(x: clampedX, y: clampedY, width: pointW, height: pointH)
    }

    /// Parses size text such as `"1920 × 1080"`, `"1280x720"`, `"800, 600"`, or `"800 600"`.
    static func parseSizeInput(_ text: String) -> (width: Int, height: Int)? {
        let separators = CharacterSet(charactersIn: "xX×*, \t")
        let tokens = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: separators)
            .filter { !$0.isEmpty }
        guard tokens.count == 2,
              let width = Int(tokens[0]),
              let height = Int(tokens[1]),
              width > 0,
              height > 0 else {
            return nil
        }
        return (width, height)
    }

    /// Clamps `rect` to fit completely inside `bounds`, enforcing `minimumSize` where `bounds` permits.
    static func clamp(_ rect: CGRect, to bounds: CGRect) -> CGRect {
        let standardized = rect.standardized
        let minDim = min(minimumSize, min(Double(bounds.width), Double(bounds.height)))
        let width = min(max(Double(standardized.width), minDim), Double(bounds.width))
        let height = min(max(Double(standardized.height), minDim), Double(bounds.height))
        let x = min(max(Double(standardized.origin.x), Double(bounds.minX)), Double(bounds.maxX) - width)
        let y = min(max(Double(standardized.origin.y), Double(bounds.minY)), Double(bounds.maxY) - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Even pixel dimensions for `rect` at `scaleFactor` (matching H.264/HEVC encoder requirements).
    static func evenPixelDimensions(for rect: CGRect, scaleFactor: Double) -> (width: Int, height: Int) {
        RecordingCoordinateMapper.evenPixelDimensions(forPointSize: rect.standardized.size, scaleFactor: scaleFactor)
    }

    /// Formatted pixel size string (e.g. `"1920 × 1080"`).
    static func formattedPixelSize(for rect: CGRect, scaleFactor: Double) -> String {
        let (w, h) = evenPixelDimensions(for: rect, scaleFactor: scaleFactor)
        return "\(w) × \(h)"
    }

    /// Hit-tests the 8 resize handles around `selection` within `hitRadius` points.
    static func hitTestHandle(
        at point: CGPoint,
        selection: CGRect,
        hitRadius: Double = 10.0
    ) -> RecordingAreaResizeHandle? {
        var bestHandle: RecordingAreaResizeHandle?
        var bestDistanceSquared = hitRadius * hitRadius
        for handle in RecordingAreaResizeHandle.allCases {
            let center = handle.position(on: selection)
            let dx = Double(point.x - center.x)
            let dy = Double(point.y - center.y)
            let distSq = dx * dx + dy * dy
            if distSq <= bestDistanceSquared {
                bestDistanceSquared = distSq
                bestHandle = handle
            }
        }
        return bestHandle
    }

    /// Places the inline action bar centered below `selection`, else above, else tucked inside the bottom edge.
    static func inlineBarOrigin(
        barSize: CGSize,
        selection: CGRect,
        in bounds: CGRect,
        gap: Double = 16.0,
        inset: Double = 12.0
    ) -> CGPoint {
        let minX = Double(bounds.minX) + inset
        let maxX = max(minX, Double(bounds.maxX) - inset - Double(barSize.width))
        let preferredX = Double(selection.midX) - Double(barSize.width) * 0.5
        let x = min(max(preferredX, minX), maxX)

        let belowY = Double(selection.minY) - gap - Double(barSize.height)
        let aboveY = Double(selection.maxY) + gap
        let minY = Double(bounds.minY) + inset
        let maxY = max(minY, Double(bounds.maxY) - inset - Double(barSize.height))

        let y: Double = if belowY >= minY {
            belowY
        } else if aboveY <= maxY {
            aboveY
        } else {
            min(max(Double(selection.minY) + gap, minY), maxY)
        }
        return CGPoint(x: x.rounded(), y: y.rounded())
    }

    /// Places the live pixel size pill above the top-right corner of `selection`, or just inside its top edge
    /// when there's no room above. Clamped inside `bounds`; callers pass the screen's `visibleFrame` so the pill
    /// never lands on the menu bar.
    static func sizePillOrigin(
        pillSize: CGSize,
        selection: CGRect,
        in bounds: CGRect,
        gap: Double = 12.0,
        inset: Double = 12.0,
        insideInset: Double = 6.0
    ) -> CGPoint {
        let aboveY = Double(selection.maxY) + gap
        let insideTopY = Double(selection.maxY) - gap - Double(pillSize.height)
        let minY = Double(bounds.minY) + inset
        let maxY = max(minY, Double(bounds.maxY) - inset - Double(pillSize.height))
        let fitsAbove = aboveY <= maxY

        let y: Double = fitsAbove ? aboveY : min(max(insideTopY, minY), maxY)

        let minX = Double(bounds.minX) + inset
        let maxX = max(minX, Double(bounds.maxX) - inset - Double(pillSize.width))
        // Above: flush with the selection's right edge. Inside: inset so it doesn't sit on the border.
        let preferredX = Double(selection.maxX) - Double(pillSize.width) - (fitsAbove ? 0 : insideInset)
        let x = min(max(preferredX, minX), maxX)
        return CGPoint(x: x.rounded(), y: y.rounded())
    }

    // MARK: - Private Helpers

    private static func validAspectRatio(_ ratio: Double?) -> Double? {
        guard let ratio, ratio.isFinite, ratio > 0 else { return nil }
        return ratio
    }

    private static func clampPoint(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(Double(point.x), Double(bounds.minX)), Double(bounds.maxX)),
            y: min(max(Double(point.y), Double(bounds.minY)), Double(bounds.maxY))
        )
    }

    private static func resizeFreeform(
        _ rect: CGRect,
        handle: RecordingAreaResizeHandle,
        to point: CGPoint,
        minDim: Double,
        in bounds: CGRect
    ) -> CGRect {
        var minX = Double(rect.minX)
        var maxX = Double(rect.maxX)
        var minY = Double(rect.minY)
        var maxY = Double(rect.maxY)

        switch handle {
        case .left, .topLeft, .bottomLeft:
            minX = min(max(Double(point.x), Double(bounds.minX)), maxX - minDim)
        case .right, .topRight, .bottomRight:
            maxX = max(min(Double(point.x), Double(bounds.maxX)), minX + minDim)
        case .top, .bottom:
            break
        }

        switch handle {
        case .bottom, .bottomLeft, .bottomRight:
            minY = min(max(Double(point.y), Double(bounds.minY)), maxY - minDim)
        case .top, .topLeft, .topRight:
            maxY = max(min(Double(point.y), Double(bounds.maxY)), minY + minDim)
        case .left, .right:
            break
        }

        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func resizeLocked(
        _ rect: CGRect,
        handle: RecordingAreaResizeHandle,
        to point: CGPoint,
        ratio: Double,
        minDim: Double,
        in bounds: CGRect
    ) -> CGRect {
        let floorW = max(minDim, minDim * ratio)
        let floorH = max(minDim, minDim / ratio)

        switch handle {
        case .topRight:
            return resizeCornerLocked(
                anchor: CGPoint(x: rect.minX, y: rect.minY),
                dirX: 1,
                dirY: 1,
                point: point,
                ratio: ratio,
                floorW: floorW,
                in: bounds
            )
        case .topLeft:
            return resizeCornerLocked(
                anchor: CGPoint(x: rect.maxX, y: rect.minY),
                dirX: -1,
                dirY: 1,
                point: point,
                ratio: ratio,
                floorW: floorW,
                in: bounds
            )
        case .bottomRight:
            return resizeCornerLocked(
                anchor: CGPoint(x: rect.minX, y: rect.maxY),
                dirX: 1,
                dirY: -1,
                point: point,
                ratio: ratio,
                floorW: floorW,
                in: bounds
            )
        case .bottomLeft:
            return resizeCornerLocked(
                anchor: CGPoint(x: rect.maxX, y: rect.maxY),
                dirX: -1,
                dirY: -1,
                point: point,
                ratio: ratio,
                floorW: floorW,
                in: bounds
            )
        case .right:
            let anchorX = Double(rect.minX)
            let limitW = min(Double(bounds.maxX) - anchorX, Double(bounds.height) * ratio)
            let rawW = Double(point.x) - anchorX
            let finalW = min(max(rawW, min(floorW, limitW)), limitW)
            let finalH = finalW / ratio
            let originY = min(max(Double(rect.midY) - finalH * 0.5, Double(bounds.minY)), Double(bounds.maxY) - finalH)
            return CGRect(x: anchorX, y: originY, width: finalW, height: finalH)
        case .left:
            let anchorX = Double(rect.maxX)
            let limitW = min(anchorX - Double(bounds.minX), Double(bounds.height) * ratio)
            let rawW = anchorX - Double(point.x)
            let finalW = min(max(rawW, min(floorW, limitW)), limitW)
            let finalH = finalW / ratio
            let originY = min(max(Double(rect.midY) - finalH * 0.5, Double(bounds.minY)), Double(bounds.maxY) - finalH)
            return CGRect(x: anchorX - finalW, y: originY, width: finalW, height: finalH)
        case .top:
            let anchorY = Double(rect.minY)
            let limitH = min(Double(bounds.maxY) - anchorY, Double(bounds.width) / ratio)
            let rawH = Double(point.y) - anchorY
            let finalH = min(max(rawH, min(floorH, limitH)), limitH)
            let finalW = finalH * ratio
            let originX = min(max(Double(rect.midX) - finalW * 0.5, Double(bounds.minX)), Double(bounds.maxX) - finalW)
            return CGRect(x: originX, y: anchorY, width: finalW, height: finalH)
        case .bottom:
            let anchorY = Double(rect.maxY)
            let limitH = min(anchorY - Double(bounds.minY), Double(bounds.width) / ratio)
            let rawH = anchorY - Double(point.y)
            let finalH = min(max(rawH, min(floorH, limitH)), limitH)
            let finalW = finalH * ratio
            let originX = min(max(Double(rect.midX) - finalW * 0.5, Double(bounds.minX)), Double(bounds.maxX) - finalW)
            return CGRect(x: originX, y: anchorY - finalH, width: finalW, height: finalH)
        }
    }

    private static func resizeCornerLocked(
        anchor: CGPoint,
        dirX: Double,
        dirY: Double,
        point: CGPoint,
        ratio: Double,
        floorW: Double,
        in bounds: CGRect
    ) -> CGRect {
        let maxW = dirX > 0 ? Double(bounds.maxX - anchor.x) : Double(anchor.x - bounds.minX)
        let maxH = dirY > 0 ? Double(bounds.maxY - anchor.y) : Double(anchor.y - bounds.minY)
        let limitW = max(0.0, min(maxW, maxH * ratio))

        let rawW = max(0.0, (Double(point.x - anchor.x)) * dirX)
        let rawH = max(0.0, (Double(point.y - anchor.y)) * dirY)
        let candidateW = (rawW / ratio >= rawH) ? rawW : (rawH * ratio)
        let finalW = min(max(candidateW, min(floorW, limitW)), limitW)
        let finalH = finalW / ratio

        let x = dirX > 0 ? Double(anchor.x) : Double(anchor.x) - finalW
        let y = dirY > 0 ? Double(anchor.y) : Double(anchor.y) - finalH
        return CGRect(x: x, y: y, width: finalW, height: finalH)
    }

    private static func evenFloor(_ value: Int) -> Int {
        max(2, value & ~1)
    }

    private static func evenCeil(_ value: Int) -> Int {
        max(2, (value + 1) & ~1)
    }

    private static func evenNearest(_ value: Int) -> Int {
        let clamped = max(2, value)
        return (clamped + (clamped & 1))
    }
}
