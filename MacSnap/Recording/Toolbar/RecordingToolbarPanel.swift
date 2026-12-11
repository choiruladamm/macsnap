import AppKit

/// Non-activating floating panel for the recording start toolbar.
final class RecordingToolbarPanel: NSPanel {
    /// Called when the panel gains or loses key status, so the UI only promises Esc/Return while they work.
    var onKeyChange: ((Bool) -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func becomeKey() {
        super.becomeKey()
        onKeyChange?(true)
    }

    override func resignKey() {
        super.resignKey()
        onKeyChange?(false)
    }
}
