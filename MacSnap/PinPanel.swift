import AppKit

/// Borderless floating panel displaying a pinned capture image.
final class PinPanel: NSPanel {
    private static let maxScreenFraction = 0.75
    private static let maxZoomScreenMultiplier = 2.0
    private static let minSideLength = 60.0
    private static let cascadeOffset = 24.0
    private static let maxCascadeSteps = 8
    private static let zoomStep = 0.005
    private static let opacityStep = 0.005
    private static let minOpacity = 0.2
    private static let maxOpacity = 1.0
    private static let escapeKeyCode: UInt16 = 53

    private static var openPanels: Set<PinPanel> = []

    private let imageAspectRatio: Double
    private let minWidth: Double

    /// Opens a floating pin window for the image at `url`.
    static func show(imageAt url: URL) {
        guard let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 else {
            Notifier.post("Could not open capture", body: url.lastPathComponent)
            return
        }

        let panel = PinPanel(image: image, title: url.lastPathComponent)
        openPanels.insert(panel)
        panel.orderFrontRegardless()
    }

    /// Pins the newest PNG in the save folder, notifying if none exists.
    static func showLastCapture() {
        guard let url = SaveFolder.latestCapture() else {
            Notifier.post("No captures to pin")
            return
        }
        show(imageAt: url)
    }

    private init(image: NSImage, title: String) {
        let naturalSize = image.size
        let ratio = Double(naturalSize.width) / Double(naturalSize.height)
        let screen = Self.targetScreen()
        let initialSize = Self.initialSize(for: naturalSize, on: screen)
        let origin = Self.initialOrigin(for: initialSize, on: screen, existingCount: Self.openPanels.count)
        let minSide = min(Self.minSideLength, min(Double(naturalSize.width), Double(naturalSize.height)))

        self.imageAspectRatio = ratio
        self.minWidth = ratio >= 1 ? minSide * ratio : minSide

        super.init(
            contentRect: NSRect(origin: origin, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.title = title
        level = .floating
        // Keep pins visible across Spaces and above full-screen apps.
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // NSPanel hides when the app deactivates by default; keep pins visible when switching apps.
        hidesOnDeactivate = false
        // Ownership lives in `openPanels` under ARC.
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true

        let imageView = NSImageView(frame: NSRect(origin: .zero, size: initialSize))
        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.autoresizingMask = [.width, .height]
        imageView.setAccessibilityLabel("Pinned capture \(title)")
        contentView = imageView
    }

    // Borderless panels refuse key status by default; allow key focus so Esc closes the focused pin.
    override var canBecomeKey: Bool { true }

    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            // Focus and raise this pin without activating MacSnap (`.nonactivatingPanel`).
            makeKeyAndOrderFront(nil)
        }
        super.sendEvent(event)
    }

    override func mouseDown(with event: NSEvent) {
        performDrag(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas
            ? Double(event.scrollingDeltaY)
            : Double(event.scrollingDeltaY) * 10.0
        guard delta != 0 else { return }

        if event.modifierFlags.contains(.command) {
            adjustOpacity(by: delta)
        } else {
            zoom(by: delta)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        close()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == Self.escapeKeyCode {
            close()
        } else {
            super.keyDown(with: event)
        }
    }

    override func close() {
        super.close()
        Self.openPanels.remove(self)
    }

    private func adjustOpacity(by delta: Double) {
        let updated = Double(alphaValue) + delta * Self.opacityStep
        alphaValue = min(max(updated, Self.minOpacity), Self.maxOpacity)
    }

    private func zoom(by delta: Double) {
        let factor = exp(delta * Self.zoomStep)
        let screenSize = (screen ?? Self.targetScreen())?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        let maxWidth = max(
            minWidth,
            min(
                Double(screenSize.width) * Self.maxZoomScreenMultiplier,
                Double(screenSize.height) * Self.maxZoomScreenMultiplier * imageAspectRatio
            )
        )
        let clampedWidth = min(max(Double(frame.width) * factor, minWidth), maxWidth)
        let clampedHeight = clampedWidth / imageAspectRatio
        let newOrigin = NSPoint(
            x: Double(frame.midX) - clampedWidth / 2,
            y: Double(frame.midY) - clampedHeight / 2
        )
        setFrame(
            NSRect(origin: newOrigin, size: NSSize(width: clampedWidth, height: clampedHeight)),
            display: true
        )
    }

    private static func targetScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouseLocation) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private static func initialSize(for naturalSize: NSSize, on screen: NSScreen?) -> NSSize {
        guard let visibleFrame = screen?.visibleFrame else { return naturalSize }
        let maxWidth = Double(visibleFrame.width) * maxScreenFraction
        let maxHeight = Double(visibleFrame.height) * maxScreenFraction
        let scale = min(1.0, min(maxWidth / Double(naturalSize.width), maxHeight / Double(naturalSize.height)))
        return NSSize(
            width: (Double(naturalSize.width) * scale).rounded(),
            height: (Double(naturalSize.height) * scale).rounded()
        )
    }

    private static func initialOrigin(for size: NSSize, on screen: NSScreen?, existingCount: Int) -> NSPoint {
        guard let visibleFrame = screen?.visibleFrame else { return .zero }
        let step = Double(existingCount % maxCascadeSteps) * cascadeOffset
        let rawX = Double(visibleFrame.midX) - Double(size.width) / 2 + step
        let rawY = Double(visibleFrame.midY) - Double(size.height) / 2 - step
        let maxX = max(Double(visibleFrame.minX), Double(visibleFrame.maxX) - Double(size.width))
        let maxY = max(Double(visibleFrame.minY), Double(visibleFrame.maxY) - Double(size.height))
        return NSPoint(
            x: min(max(rawX, Double(visibleFrame.minX)), maxX),
            y: min(max(rawY, Double(visibleFrame.minY)), maxY)
        )
    }
}
