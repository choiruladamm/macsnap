import AppKit

/// Small circular close button shown on hover in the top-left corner of a pin.
final class PinCloseButton: NSButton {
    static let diameter = 24.0

    private static let normalBackgroundAlpha = 0.62
    private static let highlightedBackgroundAlpha = 0.82
    private static let crossHalfExtent = 4.0
    private static let crossLineWidth = 1.6

    init(target: AnyObject?, action: Selector) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter))
        translatesAutoresizingMaskIntoConstraints = false
        self.target = target
        self.action = action

        title = ""
        isBordered = false
        refusesFirstResponder = true
        toolTip = "Close pin"

        wantsLayer = true
        layer?.zPosition = 20

        setAccessibilityLabel("Close pin")
        setAccessibilityIdentifier("pin-close-button")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var alignmentRectInsets: NSEdgeInsets {
        NSEdgeInsetsZero
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override var isHighlighted: Bool {
        didSet {
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let circleRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let circle = NSBezierPath(ovalIn: circleRect)

        let bgAlpha = isHighlighted ? Self.highlightedBackgroundAlpha : Self.normalBackgroundAlpha
        NSColor.black.withAlphaComponent(bgAlpha).setFill()
        circle.fill()

        NSColor.white.withAlphaComponent(0.25).setStroke()
        circle.lineWidth = 0.5
        circle.stroke()

        let midX = bounds.midX
        let midY = bounds.midY
        let half = Self.crossHalfExtent
        let cross = NSBezierPath()
        cross.move(to: NSPoint(x: midX - half, y: midY - half))
        cross.line(to: NSPoint(x: midX + half, y: midY + half))
        cross.move(to: NSPoint(x: midX - half, y: midY + half))
        cross.line(to: NSPoint(x: midX + half, y: midY - half))
        cross.lineWidth = Self.crossLineWidth
        cross.lineCapStyle = .round

        NSColor.white.withAlphaComponent(0.95).setStroke()
        cross.stroke()
    }
}
