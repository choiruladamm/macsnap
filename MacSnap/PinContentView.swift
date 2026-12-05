import AppKit

/// Hosts the pinned image, hairline border, hover close button, HUD pill, and context menu.
final class PinContentView: NSView {
    private static let cornerRadius = 8.0
    private static let closeButtonInset = 10.0
    private static let hudHorizontalMargin = 8.0
    private static let hoverFadeInDuration = 0.15
    private static let hoverFadeOutDuration = 0.2
    private static let opacityPresets = [100, 75, 50]

    private weak var panel: PinPanel?
    private let imageView = NSImageView()
    private let outerBorderLayer = CALayer()
    private let innerBorderLayer = CALayer()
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

        outerBorderLayer.cornerRadius = Self.cornerRadius
        outerBorderLayer.borderWidth = 1
        outerBorderLayer.borderColor = NSColor.black.withAlphaComponent(0.28).cgColor
        outerBorderLayer.zPosition = 10
        layer?.addSublayer(outerBorderLayer)

        innerBorderLayer.cornerRadius = Self.cornerRadius - 1
        innerBorderLayer.borderWidth = 1
        innerBorderLayer.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        innerBorderLayer.zPosition = 10
        layer?.addSublayer(innerBorderLayer)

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
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        outerBorderLayer.frame = bounds
        innerBorderLayer.frame = bounds.insetBy(dx: 1, dy: 1)
        CATransaction.commit()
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
            return closeButton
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

        menu.addItem(makeMenuItem("Copy", action: #selector(copyImage)))
        menu.addItem(makeMenuItem("Reveal in Finder", action: #selector(revealInFinder)))
        menu.addItem(.separator())

        menu.addItem(.sectionHeader(title: "Zoom"))
        menu.addItem(makeMenuItem("Actual Size (100%)", action: #selector(zoomActualSize)))
        menu.addItem(makeMenuItem("Fit", action: #selector(zoomFit)))
        menu.addItem(.separator())

        menu.addItem(.sectionHeader(title: "Opacity"))
        let currentAlpha = Double(panel?.alphaValue ?? 1.0)
        for percent in Self.opacityPresets {
            let item = makeMenuItem("\(percent)%", action: #selector(selectOpacity(_:)))
            item.tag = percent
            item.state = abs(currentAlpha - Double(percent) / 100.0) < 0.01 ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())

        menu.addItem(makeMenuItem("Close", action: #selector(closePin)))
        menu.addItem(makeMenuItem("Close All Pins", action: #selector(closeAllPins)))

        return menu
    }

    func showHUD(_ text: String) {
        hudView.show(text: text)
    }

    func hideHUD() {
        hudView.hide()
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

    private func makeMenuItem(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func copyImage() {
        panel?.copyImage()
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
