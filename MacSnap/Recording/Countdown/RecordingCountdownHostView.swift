import SwiftUI

/// Live container that observes `RecordingCountdownModel` for `RecordingCountdownController`.
struct RecordingCountdownHostView: View {
    let model: RecordingCountdownModel
    let onStartNow: () -> Void

    var body: some View {
        RecordingCountdownView(
            remaining: model.remaining,
            total: model.total,
            ringProgress: model.ringProgress,
            isKeyboardFocused: model.isKeyboardFocused,
            onStartNow: onStartNow
        )
    }
}
