import SwiftUI

/// Native inline picker content for the recording toolbar's countdown menu.
struct RecordingToolbarCountdownMenuContent: View {
    let selection: RecordingCountdownDuration
    let onSelect: (RecordingCountdownDuration) -> Void

    var body: some View {
        Picker("Countdown", selection: selectionBinding) {
            ForEach(RecordingCountdownDuration.allCases) { duration in
                Text(duration.title)
                    .tag(duration)
            }
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }

    private var selectionBinding: Binding<RecordingCountdownDuration> {
        Binding(
            get: { selection },
            set: { onSelect($0) }
        )
    }
}
