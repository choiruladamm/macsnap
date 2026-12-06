import AppKit

/// Borderless floating utility panel hosting `RecordingPostStopView`.
final class RecordingPostStopPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
