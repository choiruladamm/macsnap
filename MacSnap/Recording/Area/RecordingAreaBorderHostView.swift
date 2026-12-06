import SwiftUI

/// Live host binding `RecordingAreaBorderView` to `RecordingAreaBorderModel`.
struct RecordingAreaBorderHostView: View {
    let model: RecordingAreaBorderModel

    var body: some View {
        RecordingAreaBorderView(
            cutoutRect: model.cutoutRect,
            isDimmed: model.isDimmed
        )
    }
}
