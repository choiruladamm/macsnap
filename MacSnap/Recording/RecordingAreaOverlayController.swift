import AppKit
import CoreGraphics

/// Multi-display fullscreen overlay for drag-selecting a rectangular screen recording area.
final class RecordingAreaOverlayController {
    struct Selection {
        let rectAppKit: CGRect
        let screen: NSScreen
    }

    private var panels: [OverlayPanel] = []
    private var keyMonitor: Any?
    private var continuation: CheckedContinuation<Selection?, Never>?
    private var didPushCursor = false

    func selectArea() async -> Selection? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }

        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            presentOverlays(on: screens)
        }
    }

    func cancel() {
        finish(with: nil)
    }

    private func presentOverlays(on screens: [NSScreen]) {
        NSCursor.crosshair.push()
        didPushCursor = true

        let mouseScreen = RecordingSourceResolver.screenContainingMouse()
        for screen in screens {
            let panel = OverlayPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = false
            panel.acceptsMouseMovedEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

            let view = AreaSelectionView(
                screen: screen,
                showsHint: screen == mouseScreen,
                onComplete: { [weak self] rectInScreen in
                    self?.finish(with: Selection(rectAppKit: rectInScreen, screen: screen))
                },
                onCancel: { [weak self] in
                    self?.finish(with: nil)
                }
            )
            panel.contentView = view
            panel.orderFrontRegardless()
            if screen == mouseScreen {
                panel.makeKey()
            }
            panels.append(panel)
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.finish(with: nil)
                return nil
            }
            return event
        }
    }

    private func finish(with selection: Selection?) {
        guard let continuation else { return }
        self.continuation = nil

        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        for panel in panels {
            panel.orderOut(nil)
        }
        panels.removeAll()

        if didPushCursor {
            NSCursor.pop()
            didPushCursor = false
        }

        continuation.resume(returning: selection)
    }
}

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class AreaSelectionView: NSView {
    private static let minimumSelectionSize = 24.0

    private let screen: NSScreen
    private let showsHint: Bool
    private let onComplete: (CGRect) -> Void
    private let onCancel: () -> Void

    private var dragOrigin: CGPoint?
    private var currentPoint: CGPoint?

    init(
        screen: NSScreen,
        showsHint: Bool,
        onComplete: @escaping (CGRect) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.screen = screen
        self.showsHint = showsHint
        self.onComplete = onComplete
        self.onCancel = onCancel
        super.init(frame: CGRect(origin: .zero, size: screen.frame.size))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel()
        } else {
            super.keyDown(with: event)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel()
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        dragOrigin = local
        currentPoint = local
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragOrigin != nil else { return }
        currentPoint = convert(event.locationInWindow, from: nil)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let origin = dragOrigin else { return }
        let end = convert(event.locationInWindow, from: nil)
        let localRect = selectionRect(from: origin, to: end)
        dragOrigin = nil
        currentPoint = nil
        needsDisplay = true

        guard localRect.width >= Self.minimumSelectionSize,
              localRect.height >= Self.minimumSelectionSize else {
            return
        }

        let globalAppKitRect = CGRect(
            x: screen.frame.origin.x + localRect.origin.x,
            y: screen.frame.origin.y + localRect.origin.y,
            width: localRect.width,
            height: localRect.height
        )
        onComplete(globalAppKitRect)
    }

    override func draw(_ dirtyRect: NSRect) {
        let backdropPath = NSBezierPath(rect: bounds)
        let activeSelection = currentSelectionRect

        if let selection = activeSelection, selection.width >= 2, selection.height >= 2 {
            backdropPath.appendRect(selection)
            backdropPath.windingRule = .evenOdd
        }

        NSColor.black.withAlphaComponent(0.28).setFill()
        backdropPath.fill()

        if let selection = activeSelection, selection.width >= 2, selection.height >= 2 {
            let border = NSBezierPath(rect: selection.insetBy(dx: 0.75, dy: 0.75))
            border.lineWidth = 1.5
            NSColor.white.withAlphaComponent(0.95).setStroke()
            border.stroke()

            let scale = Double(screen.backingScaleFactor)
            let (pxW, pxH) = RecordingCoordinateMapper.evenPixelDimensions(
                forPointSize: selection.size,
                scaleFactor: scale
            )
            drawPill(
                text: "\(pxW) × \(pxH)",
                near: CGPoint(x: selection.maxX, y: selection.minY - 8),
                alignRight: true
            )
        } else if showsHint {
            drawPill(
                text: "Drag to select recording area · Esc to cancel",
                near: CGPoint(x: bounds.midX, y: bounds.maxY - 64),
                alignRight: false
            )
        }
    }

    private var currentSelectionRect: CGRect? {
        guard let origin = dragOrigin, let current = currentPoint else { return nil }
        return selectionRect(from: origin, to: current).intersection(bounds)
    }

    private func selectionRect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        )
    }

    private func drawPill(text: String, near anchor: CGPoint, alignRight: Bool) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let textSize = (text as NSString).size(withAttributes: attributes)
        let horizontalPadding = 10.0
        let verticalPadding = 5.0
        let pillSize = CGSize(
            width: textSize.width + horizontalPadding * 2,
            height: textSize.height + verticalPadding * 2
        )

        var originX = alignRight ? (Double(anchor.x) - Double(pillSize.width)) : (Double(anchor.x) - Double(pillSize.width) / 2.0)
        var originY = Double(anchor.y) - Double(pillSize.height)
        originX = min(max(originX, 12.0), Double(bounds.width) - Double(pillSize.width) - 12.0)
        originY = min(max(originY, 12.0), Double(bounds.height) - Double(pillSize.height) - 12.0)

        let pillRect = CGRect(origin: CGPoint(x: originX, y: originY), size: pillSize)
        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 7, yRadius: 7)
        NSColor.black.withAlphaComponent(0.76).setFill()
        pillPath.fill()

        NSColor.white.withAlphaComponent(0.18).setStroke()
        pillPath.lineWidth = 1
        pillPath.stroke()

        let textOrigin = CGPoint(
            x: pillRect.origin.x + horizontalPadding,
            y: pillRect.origin.y + verticalPadding
        )
        (text as NSString).draw(at: textOrigin, withAttributes: attributes)
    }
}
