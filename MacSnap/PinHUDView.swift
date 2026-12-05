import AppKit

/// Non-interactive translucent HUD pill shown briefly during zoom and opacity changes.
final class PinHUDView: NSView {
    private static let cornerRadius = 12.0
    private static let horizontalPadding = 10.0
    private static let verticalPadding = 4.0
    private static let fadeInDuration = 0.1
    private static let fadeOutDuration = 0.25

    private let label = NSTextField(labelWithString: "")
    private var isShowing = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.2).cgColor
        layer?.zPosition = 20

        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.lineBreakMode = .byClipping
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.horizontalPadding),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.horizontalPadding),
            label.topAnchor.constraint(equalTo: topAnchor, constant: Self.verticalPadding),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.verticalPadding),
        ])

        alphaValue = 0
        isHidden = true
        setAccessibilityIdentifier("pin-hud")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func show(text: String) {
        isShowing = true
        label.stringValue = text
        setAccessibilityLabel(text)
        isHidden = false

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
}
