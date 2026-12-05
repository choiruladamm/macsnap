import SwiftUI

/// Inline text field for renaming a capture in-place, committing on Return or blur and cancelling on Escape.
struct LibraryRenameField: View {
    @Binding var text: String
    let font: Font
    let onCommit: () -> Void
    let onCancel: () -> Void

    @FocusState private var isFocused: Bool
    @State private var didGainFocus = false
    @State private var didFinish = false

    var body: some View {
        TextField("Capture Name", text: $text)
            .font(font)
            .textFieldStyle(.roundedBorder)
            .focused($isFocused)
            .accessibilityLabel("Rename Capture")
            .onSubmit {
                finish(commit: true)
            }
            .onExitCommand {
                finish(commit: false)
            }
            .onAppear {
                Task {
                    isFocused = true
                }
            }
            .onChange(of: isFocused) { _, focused in
                if focused {
                    didGainFocus = true
                } else if didGainFocus {
                    finish(commit: true)
                }
            }
    }

    private func finish(commit: Bool) {
        guard !didFinish else { return }
        didFinish = true
        if commit {
            onCommit()
        } else {
            onCancel()
        }
    }
}
