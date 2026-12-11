import AppKit

/// Borderless floating utility panel hosting `RecordingPostStopView`.
/// Not `final`: the core tests subclass it to track ordering without putting a window on screen.
class RecordingPostStopPanel: NSPanel {
    /// Bottom-right corner the card stays pinned to, and the area it must stay inside.
    /// AppKit keeps the top-left corner when SwiftUI resizes the window, which pushed the card
    /// off the right edge (it is created before SwiftUI reports its real width).
    var bottomRightAnchor: CGPoint?
    var anchorBounds: CGRect?
    /// Returns true when Escape should close an open popover or inline confirmation instead of
    /// propagating to the card's close shortcut.
    var shouldInterceptEscape: (() -> Bool)?
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if Self.isPlainEscapeEvent(event), shouldInterceptEscape?() == true {
            onEscape?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        guard let bottomRightAnchor else {
            super.setFrame(frameRect, display: flag)
            return
        }
        let origin = Self.pinnedOrigin(size: frameRect.size, bottomRight: bottomRightAnchor, bounds: anchorBounds)
        super.setFrame(NSRect(origin: origin, size: frameRect.size), display: flag)
    }

    /// True for an unmodified Escape keyDown event (keyCode 53).
    nonisolated static func isPlainEscapeEvent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == 53 else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        return modifiers.isEmpty
    }

    /// Origin that keeps `bottomRight` fixed, clamped so the whole card stays inside `bounds`.
    nonisolated static func pinnedOrigin(size: CGSize, bottomRight: CGPoint, bounds: CGRect?) -> CGPoint {
        var x = Double(bottomRight.x) - Double(size.width)
        var y = Double(bottomRight.y)
        if let bounds {
            x = min(max(x, Double(bounds.minX)), max(Double(bounds.minX), Double(bounds.maxX) - Double(size.width)))
            y = min(max(y, Double(bounds.minY)), max(Double(bounds.minY), Double(bounds.maxY) - Double(size.height)))
        }
        return CGPoint(x: x.rounded(), y: y.rounded())
    }
}
