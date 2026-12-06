import AppKit

/// Click-through, non-activating borderless panel for the area-mode recording indicator.
final class RecordingAreaBorderPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
