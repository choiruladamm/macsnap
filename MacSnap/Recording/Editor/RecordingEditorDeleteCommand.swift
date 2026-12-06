import SwiftUI

extension FocusedValues {
    @Entry var recordingEditorDeleteContext: RecordingEditorDeleteContext?
}

/// Edit-menu-style Delete command targeting the active Recording Editor's selected zoom segment.
struct RecordingEditorDeleteCommand: View {
    @FocusedValue(\.recordingEditorDeleteContext) private var deleteContext

    var body: some View {
        Button("Delete Zoom Segment") {
            deleteContext?.deleteSelectedSegment()
        }
        .keyboardShortcut(.delete, modifiers: [])
        .disabled(deleteContext == nil)
    }
}
