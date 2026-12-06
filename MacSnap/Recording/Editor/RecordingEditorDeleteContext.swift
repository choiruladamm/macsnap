import Foundation

/// Comparable value published via `FocusedValues` so the Edit-menu Delete command targets
/// the active Recording Editor window without invalidating dependents on every render pass.
struct RecordingEditorDeleteContext: Equatable {
    let model: RecordingEditorModel
    let undoManager: UndoManager?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.undoManager === rhs.undoManager
    }

    func deleteSelectedSegment() {
        model.deleteSelectedSegment(undoManager: undoManager)
    }
}
