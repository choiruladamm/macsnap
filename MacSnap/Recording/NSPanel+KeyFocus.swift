import AppKit

extension NSPanel {
    /// Makes a non-activating panel key now, and once more when the run loop is back in default mode.
    ///
    /// A panel shown from a menu-bar menu action is made key while the menu is still tracking; when the
    /// menu closes, AppKit hands key status back to whatever had it before, so Esc and Return went
    /// nowhere until the user clicked the panel. The second attempt runs only after tracking ends.
    func makeKeyNowAndAfterMenuTracking() {
        makeKey()
        perform(#selector(makeKeyIfStillShown), with: nil, afterDelay: 0, inModes: [.default])
    }

    @objc private func makeKeyIfStillShown() {
        guard isVisible, !isKeyWindow else { return }
        makeKey()
    }
}
