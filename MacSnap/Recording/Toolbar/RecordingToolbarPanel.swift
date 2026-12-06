import AppKit

/// Non-activating floating panel for the recording start toolbar.
final class RecordingToolbarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
