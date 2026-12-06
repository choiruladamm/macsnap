import AppKit

/// Non-activating floating panel for the recording HUD. It can become key only for the discard
/// popover, so clicking controls never takes focus from the app being recorded.
final class RecordingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
