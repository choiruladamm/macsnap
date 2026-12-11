import Foundation
import Observation

/// Observable state driving `RecordingCountdownView`.
@Observable
final class RecordingCountdownModel {
    var remaining: Int
    let total: Int
    var ringProgress: Double
    /// The countdown panel is key, so Return and Esc reach it.
    var isKeyboardFocused = false

    init(remaining: Int, total: Int, ringProgress: Double = 1.0) {
        self.remaining = remaining
        self.total = max(1, total)
        self.ringProgress = ringProgress
    }
}
