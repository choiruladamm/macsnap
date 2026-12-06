import AppKit

/// Non-interactive glass capsule HUD shown briefly during zoom and opacity changes,
/// matching the Library's glass capsule and SF Symbols visual language.
final class PinHUDView: NSView {
    private static let horizontalPadding = 11.0
    private static let verticalPadding = 5.0
    private static let contentSpacing = 5.0
    private static let symbolPointSize = 11.0
    private static let fadeInDuration = 0.1
    private static let fadeOutDuration = 0.25

    private let backdropView: NSView
    private let borderLayer = CALayer()
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var isShowing = false

    override init(frame frameRect: NSRect) {
        if #available(macOS 26, *) {
            let glassView = NSGlassEffectView()
            glassView.style = .regular
            self.backdropView = glassView
        } else {
            let effectView = NSVisualEffectView()
            effectView.material = .hudWindow
            effectView.blendingMode = .withinWindow
            effectView.state = .active
            effectView.wantsLayer = true
            effectView.layer?.masksToBounds = true
            self.backdropView = effectView
        }

        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.zPosition = 20

        backdropView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backdropView)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.contentTintColor = .labelColor
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setAccessibilityElement(false)
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        label.textColor = .labelColor
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityElement(false)
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        let stack = NSStackView(views: [iconView, label])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = Self.contentSpacing
        stack.setHuggingPriority(.required, for: .horizontal)
        stack.setHuggingPriority(.required, for: .vertical)
        stack.edgeInsets = NSEdgeInsets(
            top: Self.verticalPadding,
            left: Self.horizontalPadding,
            bottom: Self.verticalPadding,
            right: Self.horizontalPadding
        )

        if #available(macOS 26, *), let glassView = backdropView as? NSGlassEffectView {
            glassView.contentView = stack
        } else {
            backdropView.addSubview(stack)
        }

        if let container = stack.superview {
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                stack.topAnchor.constraint(equalTo: container.topAnchor),
                stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        }

        borderLayer.zPosition = 10
        layer?.addSublayer(borderLayer)

        NSLayoutConstraint.activate([
            backdropView.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdropView.trailingAnchor.constraint(equalTo: trailingAnchor),
            backdropView.topAnchor.constraint(equalTo: topAnchor),
            backdropView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        alphaValue = 0
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityIdentifier("pin-hud")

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

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        let capsuleRadius = bounds.height / 2
        if #available(macOS 26, *), let glassView = backdropView as? NSGlassEffectView {
            glassView.cornerRadius = capsuleRadius
        } else {
            backdropView.layer?.cornerRadius = capsuleRadius
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.frame = bounds
        borderLayer.cornerRadius = capsuleRadius
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    func show(text: String, symbolName: String, accessibilityLabel: String) {
        isShowing = true
        let config = NSImage.SymbolConfiguration(pointSize: Self.symbolPointSize, weight: .semibold)
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        iconView.image = image
        iconView.isHidden = (image == nil)

        label.stringValue = text
        setAccessibilityLabel(accessibilityLabel)
        isHidden = false
        needsLayout = true

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            alphaValue = 1
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeInDuration
            animator().alphaValue = 1
        }
    }

    func hide() {
        isShowing = false

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            alphaValue = 0
            isHidden = true
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeOutDuration
            animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isShowing else { return }
                self.isHidden = true
            }
        }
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
            borderLayer.borderWidth = needsBorder ? (highContrast ? 1.5 : 1.0) : 0.0
            borderLayer.borderColor = needsBorder ? NSColor.separatorColor.cgColor : nil
        }
    }
}
