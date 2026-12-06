import AppKit

/// Hosts the pinned image, semantic hairline border, hover glass close button, HUD pill, and context menu.
final class PinContentView: NSView, NSDraggingSource {
    private static let cornerRadius = LibraryLayout.thumbnailCornerRadius
    private static let closeButtonInset = 8.0
    private static let hudHorizontalMargin = 12.0
    private static let hoverFadeInDuration = 0.15
    private static let hoverFadeOutDuration = 0.2
    private static let opacityPresets = [100, 75, 50]

    private weak var panel: PinPanel?
    private let imageView = NSImageView()
    private let borderLayer = CALayer()
    private let hudView = PinHUDView()
    private lazy var closeButton = PinCloseButton(target: self, action: #selector(closePin))

    private var hoverTrackingArea: NSTrackingArea?
    private var isHovered = false

    init(frame frameRect: NSRect, image: NSImage, title: String, panel: PinPanel) {
        self.panel = panel
        super.init(frame: frameRect)

        wantsLayer = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.masksToBounds = true

        imageView.frame = bounds
        imageView.autoresizingMask = [.width, .height]
        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.setAccessibilityLabel("Pinned capture \(title)")
        addSubview(imageView)

        borderLayer.cornerRadius = Self.cornerRadius
        borderLayer.zPosition = 10
        layer?.addSublayer(borderLayer)

        closeButton.alphaValue = 0
        closeButton.isHidden = true
        addSubview(closeButton)
        addSubview(hudView)

        NSLayoutConstraint.activate([
            closeButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.closeButtonInset),
            closeButton.topAnchor.constraint(equalTo: topAnchor, constant: Self.closeButtonInset),
            closeButton.widthAnchor.constraint(equalToConstant: PinCloseButton.diameter),
            closeButton.heightAnchor.constraint(equalToConstant: PinCloseButton.diameter),

            hudView.centerXAnchor.constraint(equalTo: centerXAnchor),
            hudView.centerYAnchor.constraint(equalTo: centerYAnchor),
            hudView.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -Self.hudHorizontalMargin),
        ])

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(accessibilityDisplayOptionsDidChange),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )

        updateBorderAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorderAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        if isHovered {
            options.insert(.assumeInside)
        }
        let area = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        guard bounds.contains(localPoint) else { return nil }
        if !closeButton.isHidden, closeButton.frame.contains(localPoint) {
            return closeButton.hitTest(localPoint) ?? closeButton
        }
        return self
    }

    override func mouseEntered(with event: NSEvent) {
        setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(false)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false

        menu.addItem(makeMenuItem("Copy", systemImage: "doc.on.doc", action: #selector(copyImage)))
        menu.addItem(makeMenuItem("Add to Shelf", systemImage: "tray.and.arrow.down", action: #selector(addToShelf)))
        menu.addItem(makeMenuItem("Reveal in Finder", systemImage: "folder", action: #selector(revealInFinder)))
        menu.addItem(.separator())

        menu.addItem(.sectionHeader(title: "Zoom"))
        menu.addItem(makeMenuItem("Actual Size (100%)", systemImage: "1.magnifyingglass", action: #selector(zoomActualSize)))
        menu.addItem(makeMenuItem("Fit", systemImage: "arrow.down.right.and.arrow.up.left", action: #selector(zoomFit)))
        menu.addItem(.separator())

        menu.addItem(.sectionHeader(title: "Opacity"))
        let currentAlpha = Double(panel?.alphaValue ?? 1.0)
        for percent in Self.opacityPresets {
            let item = makeMenuItem("\(percent)%", systemImage: nil, action: #selector(selectOpacity(_:)))
            item.tag = percent
            item.state = abs(currentAlpha - Double(percent) / 100.0) < 0.01 ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())

        menu.addItem(makeMenuItem("Close", systemImage: "xmark", action: #selector(closePin)))
        menu.addItem(makeMenuItem("Close All Pins", systemImage: "xmark.circle", action: #selector(closeAllPins)))

        return menu
    }

    func showHUD(_ text: String, symbolName: String, accessibilityLabel: String) {
        hudView.show(text: text, symbolName: symbolName, accessibilityLabel: accessibilityLabel)
    }

    func hideHUD() {
        hudView.hide()
    }

    /// Starts a file-URL drag session so Option-dragging a pin drops the capture onto the shelf or another app.
    func beginFileDrag(with event: NSEvent, fileURL: URL) {
        let draggingItem = NSDraggingItem(pasteboardWriter: fileURL as NSURL)
        let localPoint = convert(event.locationInWindow, from: nil)
        let previewMaxSide = 96.0
        let imageSize = imageView.image?.size ?? NSSize(width: previewMaxSide, height: previewMaxSide)
        let scale = min(1.0, previewMaxSide / max(1.0, max(Double(imageSize.width), Double(imageSize.height))))
        let previewSize = NSSize(
            width: max(32.0, (Double(imageSize.width) * scale).rounded()),
            height: max(32.0, (Double(imageSize.height) * scale).rounded())
        )
        let dragFrame = NSRect(
            x: Double(localPoint.x) - Double(previewSize.width) / 2.0,
            y: Double(localPoint.y) - Double(previewSize.height) / 2.0,
            width: Double(previewSize.width),
            height: Double(previewSize.height)
        )
        draggingItem.setDraggingFrame(dragFrame, contents: imageView.image)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        [.copy, .link]
    }

    @objc private func accessibilityDisplayOptionsDidChange() {
        updateBorderAppearance()
    }

    private func updateBorderAppearance() {
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        effectiveAppearance.performAsCurrentDrawingAppearance {
            borderLayer.borderWidth = highContrast ? 1.5 : 1.0
            borderLayer.borderColor = NSColor.separatorColor.cgColor
        }
    }

    private func setHovered(_ hovered: Bool) {
        guard hovered != isHovered else { return }
        isHovered = hovered

        if hovered {
            closeButton.isHidden = false
        }

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            closeButton.alphaValue = hovered ? 1 : 0
            if !hovered { closeButton.isHidden = true }
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = hovered ? Self.hoverFadeInDuration : Self.hoverFadeOutDuration
            closeButton.animator().alphaValue = hovered ? 1 : 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isHovered else { return }
                self.closeButton.isHidden = true
            }
        }
    }

    private func makeMenuItem(_ title: String, systemImage: String?, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        if let systemImage {
            item.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)
        }
        return item
    }

    @objc private func copyImage() {
        panel?.copyImage()
    }

    @objc private func addToShelf() {
        panel?.addToShelf()
    }

    @objc private func revealInFinder() {
        panel?.revealInFinder()
    }

    @objc private func zoomActualSize() {
        panel?.zoomToActualSize()
    }

    @objc private func zoomFit() {
        panel?.zoomToFit()
    }

    @objc private func selectOpacity(_ sender: NSMenuItem) {
        panel?.setOpacity(Double(sender.tag) / 100.0)
    }

    @objc private func closePin() {
        panel?.close()
    }

    @objc private func closeAllPins() {
        PinPanel.closeAll()
    }
}
