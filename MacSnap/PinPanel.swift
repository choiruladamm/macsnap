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
    private static let hudVisibleDuration: Duration = .seconds(1)

    private(set) var imageURL: URL
    private let naturalSize: NSSize
    private let imageAspectRatio: Double
    private let minWidth: Double
    private var pinContentView: PinContentView?
    private var hudHideTask: Task<Void, Never>?

    /// Opens a floating pin window for the image at `url`.
    static func show(imageAt url: URL) {
        guard let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 else {
            Notifier.post("Could not open capture", body: url.lastPathComponent)
            return
        }

        let panel = PinPanel(image: image, url: url)
        PinStore.shared.add(panel)
        panel.orderFrontRegardless()
    }

    /// Pins the newest PNG in the save folder, notifying if none exists.
    static func showLastCapture() {
        guard let url = SaveFolder.latestCapture() else {
            Notifier.post("No captures to pin", body: "Take a screenshot first, then pin it.")
            return
        }
        show(imageAt: url)
    }

    /// Closes every currently open pin window.
    static func closeAll() {
        PinStore.shared.closeAll()
    }

    private init(image: NSImage, url: URL) {
        let naturalSize = image.size
        let ratio = Double(naturalSize.width) / Double(naturalSize.height)
        let screen = Self.targetScreen()
        let initialSize = Self.initialSize(for: naturalSize, on: screen)
        let origin = Self.initialOrigin(for: initialSize, on: screen, existingCount: PinStore.shared.count)
        let minSide = min(Self.minSideLength, min(Double(naturalSize.width), Double(naturalSize.height)))

        self.imageURL = url
        self.naturalSize = naturalSize
        self.imageAspectRatio = ratio
        self.minWidth = ratio >= 1 ? minSide * ratio : minSide

        super.init(
            contentRect: NSRect(origin: origin, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        title = url.lastPathComponent
        level = .floating
        // Keep pins visible across Spaces and above full-screen apps.
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // NSPanel hides when the app deactivates by default; keep pins visible when switching apps.
        hidesOnDeactivate = false
        // Ownership lives in `PinStore.shared` under ARC.
        isReleasedWhenClosed = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true

        let pinView = PinContentView(
            frame: NSRect(origin: .zero, size: initialSize),
            image: image,
            title: url.lastPathComponent,
            panel: self
        )
        pinView.autoresizingMask = [.width, .height]
        contentView = pinView
        pinContentView = pinView
    }

    // Borderless panels refuse key status by default; allow key focus so Esc and ⌘W close the focused pin.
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
        if event.clickCount == 2 {
            close()
        } else if event.modifierFlags.contains(.option), let pinContentView,
                  FileManager.default.fileExists(atPath: imageURL.path(percentEncoded: false)) {
            pinContentView.beginFileDrag(with: event, fileURL: imageURL)
        } else {
            performDrag(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas
            ? Double(event.scrollingDeltaY)
            : Double(event.scrollingDeltaY) * 10.0
        guard delta != 0 else { return }

        if event.modifierFlags.contains(.command) {
            setOpacity(Double(alphaValue) + delta * Self.opacityStep)
        } else {
            zoom(by: delta)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == Self.escapeKeyCode {
            close()
        } else {
            super.keyDown(with: event)
        }
    }

    override func close() {
        hudHideTask?.cancel()
        hudHideTask = nil
        super.close()
        PinStore.shared.remove(self)
    }

    func copyImage() {
        Clipboard.copyPNG(at: imageURL)
    }

    func revealInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([imageURL])
    }

    func addToShelf() {
        ShelfPanel.addAndShow([imageURL])
    }

    func updateImageURL(_ newURL: URL) {
        imageURL = newURL
        title = newURL.lastPathComponent
    }

    func zoomToActualSize() {
        resizeCentered(to: naturalSize)
        showZoomHUD()
    }

    func zoomToFit() {
        let fitSize = Self.initialSize(for: naturalSize, on: screen ?? Self.targetScreen())
        resizeCentered(to: fitSize)
        showZoomHUD()
    }

    func setOpacity(_ opacity: Double) {
        alphaValue = min(max(opacity, Self.minOpacity), Self.maxOpacity)
        showOpacityHUD()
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
        resizeCentered(to: NSSize(width: clampedWidth, height: clampedHeight))
        showZoomHUD()
    }

    private func resizeCentered(to size: NSSize) {
        let newOrigin = NSPoint(
            x: Double(frame.midX) - Double(size.width) / 2,
            y: Double(frame.midY) - Double(size.height) / 2
        )
        setFrame(NSRect(origin: newOrigin, size: size), display: true)
        invalidateShadow()
    }

    private func showZoomHUD() {
        let percent = Int((Double(frame.width) / Double(naturalSize.width) * 100).rounded())
        showHUD("\(percent)%", symbolName: "magnifyingglass", accessibilityLabel: "Zoom \(percent)%")
    }

    private func showOpacityHUD() {
        let percent = Int((Double(alphaValue) * 100).rounded())
        showHUD("Opacity \(percent)%", symbolName: "circle.lefthalf.filled", accessibilityLabel: "Opacity \(percent)%")
    }

    private func showHUD(_ text: String, symbolName: String, accessibilityLabel: String) {
        hudHideTask?.cancel()
        pinContentView?.showHUD(text, symbolName: symbolName, accessibilityLabel: accessibilityLabel)
        hudHideTask = Task { [weak self] in
            try? await Task.sleep(for: Self.hudVisibleDuration)
            guard !Task.isCancelled else { return }
            self?.pinContentView?.hideHUD()
        }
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
