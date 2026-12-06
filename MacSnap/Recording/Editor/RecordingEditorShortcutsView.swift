import SwiftUI

/// "Keyboard Shortcuts" popover listing every Recording Editor key binding.
struct RecordingEditorShortcutsView: View {
    static let shortcuts: [(keys: String, action: String)] = [
        ("Space", "Play / Pause"),
        ("J  K  L", "Reverse · Stop · Forward (repeat to speed up)"),
        ("←  →", "Step one frame"),
        ("⇧←  ⇧→", "Jump 1 second"),
        ("I  O", "Set trim in / out at playhead"),
        ("Z", "Add zoom at playhead"),
        ("⌫", "Delete selected zoom"),
        ("Esc", "Clear selection"),
        ("⌘Z  ⇧⌘Z", "Undo / Redo"),
        ("⌘E", "Export"),
        ("⌥⌘I", "Show / hide inspector"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Keyboard Shortcuts")
                .font(.headline)

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                ForEach(Self.shortcuts, id: \.keys) { shortcut in
                    GridRow {
                        Text(shortcut.keys)
                            .font(.callout.weight(.medium))
                            .monospacedDigit()
                            .gridColumnAlignment(.trailing)
                        Text(shortcut.action)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(16)
        .fixedSize()
    }
}
