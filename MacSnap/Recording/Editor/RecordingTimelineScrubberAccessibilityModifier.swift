import SwiftUI

/// Attaches the live playhead timecode as the ruler scrubber's accessibility value without subscribing
/// `RecordingTimelineRulerView` or `RecordingTimelineView` to 30 Hz `currentTime` updates.
struct RecordingTimelineScrubberAccessibilityModifier: ViewModifier {
    let model: RecordingEditorModel

    func body(content: Content) -> some View {
        content
            .accessibilityLabel("Timeline scrubber")
            .accessibilityValue(RecordingTransportBarView.formatTimecode(model.currentTime))
    }
}
