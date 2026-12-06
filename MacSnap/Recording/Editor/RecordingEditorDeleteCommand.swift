import SwiftUI

extension FocusedValues {
    @Entry var recordingEditorDeleteContext: RecordingEditorDeleteContext?
}

/// Edit-menu Delete command (no key equivalent: ⌫/⌦ are handled inside the editor window only, so AppKit panels never delete a segment) targeting the active Recording Editor's selected zoom segment.
struct RecordingEditorDeleteCommand: View {
    @FocusedValue(\.recordingEditorDeleteContext) private var deleteContext

    var body: some View {
        Button("Delete Zoom Segment") {
            deleteContext?.deleteSelectedSegment()
        }
        .disabled(deleteContext == nil)
    }
}
