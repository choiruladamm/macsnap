import Foundation

/// Evaluated keyboard-shortcut overlay pill state at a single instant on the video timeline.
nonisolated struct ShortcutOverlayState: Equatable, Sendable {
    let display: String
    let repeatCount: Int
    let opacity: Double

    /// Formatted text shown in the pill (e.g. `"⌘C"`, `"⇧⌘4"`, or `"⌘Z ×3"`).
    var formattedLabel: String {
        repeatCount > 1 ? "\(display) ×\(repeatCount)" : display
    }
}
