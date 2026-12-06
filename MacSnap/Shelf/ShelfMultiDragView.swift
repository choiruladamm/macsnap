import AppKit

/// Transparent AppKit drag-source overlay that starts a multi-file `NSDraggingSession`
/// so all held shelf files can be dropped together into Finder or any other macOS app.
final class ShelfMultiDragView: NSView, NSDraggingSource {
    var itemsProvider: () -> [(url: URL, image: NSImage)] = { [] }
    var onDragStateChanged: (Bool) -> Void = { _ in }

    private var mouseDownEvent: NSEvent?
    private var didStartDrag = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
        didStartDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !didStartDrag, let startEvent = mouseDownEvent else { return }
        let dx = Double(event.locationInWindow.x - startEvent.locationInWindow.x)
        let dy = Double(event.locationInWindow.y - startEvent.locationInWindow.y)
        guard hypot(dx, dy) >= ShelfLayout.dragDistanceThreshold else { return }

        let entries = itemsProvider()
        guard !entries.isEmpty else { return }

        didStartDrag = true
        onDragStateChanged(true)

        let localPoint = convert(startEvent.locationInWindow, from: nil)
        let previewSide = ShelfLayout.thumbnailSize
        let draggingItems = entries.enumerated().map { index, entry -> NSDraggingItem in
            let draggingItem = NSDraggingItem(pasteboardWriter: entry.url as NSURL)
            let stackIndex = min(index, ShelfLayout.maxStackPreviewItems - 1)
            let offset = Double(stackIndex) * ShelfLayout.stackPreviewOffset
            let frame = NSRect(
                x: Double(localPoint.x) - previewSide / 2.0 + offset,
                y: Double(localPoint.y) - previewSide / 2.0 - offset,
                width: previewSide,
                height: previewSide
            )
            draggingItem.setDraggingFrame(frame, contents: entry.image)
            return draggingItem
        }

        beginDraggingSession(with: draggingItems, event: startEvent, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownEvent = nil
        didStartDrag = false
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        // Never offer `.move` from the shelf: the shelf only holds references and must not relocate user files.
        [.copy, .link]
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        mouseDownEvent = nil
        didStartDrag = false
        onDragStateChanged(false)
    }
}
