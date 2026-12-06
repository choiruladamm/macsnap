import SwiftUI

/// Borderless, non-activating floating panel docked to a screen edge that holds temporary file references.
final class ShelfPanel: NSPanel {
    private static let escapeKeyCode: UInt16 = 53
    private static let layoutAnimationDuration = 0.16

    static let shared = ShelfPanel(store: .shared)

    private let store: ShelfStore

    /// Toggles shelf visibility without activating MacSnap.
    static func toggle() {
        if shared.isVisible {
            shared.hide()
        } else {
            shared.show()
        }
    }

    /// Shows the shelf docked to the screen under the cursor and refreshes held file availability.
    static func show() {
        shared.show()
    }

    /// Hides the shelf while preserving held session items.
    static func hide() {
        shared.hide()
    }

    /// Adds file URLs to the shelf and brings the shelf onto screen.
    static func addAndShow(_ urls: [URL]) {
        shared.store.add(urls: urls)
        shared.show()
    }

    private init(store: ShelfStore) {
        self.store = store
        let screen = Self.targetScreen()
        let initialFrame = Self.targetFrame(forItemCount: store.count, edge: store.dockedEdge, verticalPosition: store.verticalPosition, on: screen)

        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        title = "Shelf"
        level = .floating
        // Keep the shelf visible across Spaces and above full-screen apps, matching `PinPanel`.
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // NSPanel hides on deactivate by default; keep the shelf floating when switching apps.
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true

        let hostingView = ShelfHostingView(
            rootView: ShelfView(
                store: store,
                onClose: { [weak self] in self?.hide() },
                onPanelLayoutNeeded: { [weak self] in self?.updateFrameForCurrentContent(animated: true) },
                onDragEnded: { [weak self] in self?.dockAfterDrag() }
            )
        )
        hostingView.frame = NSRect(origin: .zero, size: initialFrame.size)
        hostingView.autoresizingMask = [.width, .height]
        // The panel frame is computed by `targetFrame`; don't let SwiftUI's minimum size
        // grow the window (AppKit grows it downward from the top-left, off the screen).
        hostingView.sizingOptions = []
        contentView = hostingView
    }

    // Allow key focus on click so Esc and ⌘W hide the shelf without activating MacSnap.
    override var canBecomeKey: Bool { true }

    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            makeKeyAndOrderFront(nil)
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            hide()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == Self.escapeKeyCode {
            hide()
        } else {
            super.keyDown(with: event)
        }
    }

    override func close() {
        hide()
    }

    func show() {
        store.refreshAvailability()
        let screen = Self.targetScreen()
        let frame = Self.targetFrame(forItemCount: store.count, edge: store.dockedEdge, verticalPosition: store.verticalPosition, on: screen)
        setFrame(frame, display: true)
        invalidateShadow()
        orderFrontRegardless()
        store.isVisible = true
    }

    func hide() {
        orderOut(nil)
        store.isVisible = false
    }

    private func updateFrameForCurrentContent(animated: Bool) {
        guard isVisible else { return }
        let targetScreen = screen ?? Self.targetScreen()
        let nextFrame = Self.targetFrame(forItemCount: store.count, edge: store.dockedEdge, verticalPosition: store.verticalPosition, on: targetScreen)
        guard nextFrame != frame else { return }

        if !animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            setFrame(nextFrame, display: true)
            invalidateShadow()
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.layoutAnimationDuration
            animator().setFrame(nextFrame, display: true)
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                self?.invalidateShadow()
            }
        }
    }

    /// After the user drags the header: dock to the nearest side of the screen the shelf is on,
    /// keeping the height they dropped it at.
    private func dockAfterDrag() {
        guard let visibleFrame = (screen ?? Self.targetScreen())?.visibleFrame, visibleFrame.height > 0 else { return }
        store.dockedEdge = ShelfEdge.nearest(toMidX: Double(frame.midX), in: visibleFrame)
        store.verticalPosition = min(max((Double(frame.midY) - Double(visibleFrame.minY)) / Double(visibleFrame.height), 0), 1)
        updateFrameForCurrentContent(animated: true)
    }

    private static func targetFrame(forItemCount count: Int, edge: ShelfEdge, verticalPosition: Double = 0.5, on screen: NSScreen?) -> NSRect {
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxHeight = min(ShelfLayout.maxPanelHeight, max(ShelfLayout.emptyPanelHeight, Double(visibleFrame.height) - 48.0))
        let size = CGSize(
            width: ShelfLayout.panelWidth,
            height: ShelfLayout.panelHeight(forItemCount: count, maxHeight: maxHeight)
        )
        let origin = edge.panelOrigin(for: size, in: visibleFrame, centerYFraction: verticalPosition)
        return NSRect(origin: origin, size: size)
    }

    private static func targetScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouseLocation) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }
}
