import AppKit

/// Circular glass close button shown on hover in the top-left corner of a pin,
/// matching the Library's glass capsule and SF Symbols visual language.
final class PinCloseButton: NSView {
    static let diameter = 26.0

    private static let symbolPointSize = 11.0

    private let button = FirstMouseCloseButton()
    private let fallbackBorderLayer = CALayer()
    private let backdropView: NSView

    init(target: AnyObject?, action: Selector) {
        if #available(macOS 26, *) {
            let glassView = NSGlassEffectView()
            glassView.style = .regular
            glassView.cornerRadius = Self.diameter / 2
            if #available(macOS 27, *) {
                glassView.effectIsInteractive = true
            }
            self.backdropView = glassView
        } else {
            let effectView = NSVisualEffectView()
            effectView.material = .hudWindow
            effectView.blendingMode = .withinWindow
            effectView.state = .active
            effectView.wantsLayer = true
            effectView.layer?.cornerRadius = Self.diameter / 2
            effectView.layer?.masksToBounds = true
            self.backdropView = effectView
        }

        super.init(frame: NSRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter))
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.zPosition = 20

        backdropView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backdropView)

        configureButton(target: target, action: action)

        if #available(macOS 26, *), let glassView = backdropView as? NSGlassEffectView {
            glassView.contentView = button
        } else {
            backdropView.addSubview(button)
        }

        if let container = button.superview {
            NSLayoutConstraint.activate([
                button.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                button.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                button.topAnchor.constraint(equalTo: container.topAnchor),
                button.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        }

        fallbackBorderLayer.cornerRadius = Self.diameter / 2
        fallbackBorderLayer.zPosition = 10
        layer?.addSublayer(fallbackBorderLayer)

        NSLayoutConstraint.activate([
            backdropView.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdropView.trailingAnchor.constraint(equalTo: trailingAnchor),
            backdropView.topAnchor.constraint(equalTo: topAnchor),
            backdropView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(accessibilityDisplayOptionsDidChange),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fallbackBorderLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        guard bounds.contains(localPoint) else { return nil }
        return button
    }

    private func configureButton(target: AnyObject?, action: Selector) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.target = target
        button.action = action
        button.title = ""
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.imagePosition = .imageOnly
        button.refusesFirstResponder = true
        button.toolTip = "Close pin"
        button.contentTintColor = .labelColor

        let config = NSImage.SymbolConfiguration(pointSize: Self.symbolPointSize, weight: .semibold)
        let image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close pin")?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        button.image = image

        button.setAccessibilityLabel("Close pin")
        button.setAccessibilityIdentifier("pin-close-button")
    }

    @objc private func accessibilityDisplayOptionsDidChange() {
        updateAppearance()
    }

    private func updateAppearance() {
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let needsBorder: Bool
        if #available(macOS 26, *) {
            needsBorder = highContrast
        } else {
            needsBorder = true
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            fallbackBorderLayer.borderWidth = needsBorder ? (highContrast ? 1.5 : 1.0) : 0.0
            fallbackBorderLayer.borderColor = needsBorder ? NSColor.separatorColor.cgColor : nil
        }
    }
}

/// Button subclass that triggers on first click inside a nonactivating floating panel without dragging the panel.
private final class FirstMouseCloseButton: NSButton {
    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}
