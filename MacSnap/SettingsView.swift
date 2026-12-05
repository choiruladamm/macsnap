import KeyboardShortcuts
import SwiftUI

struct SettingsView: View {
    var body: some View {
        Form {
            Section("Shortcuts") {
                KeyboardShortcuts.Recorder("Capture Area", name: .captureArea)
                KeyboardShortcuts.Recorder("Capture Window", name: .captureWindow)
                KeyboardShortcuts.Recorder("Capture Screen", name: .captureScreen)
                KeyboardShortcuts.Recorder("Grab Text", name: .grabText)
                KeyboardShortcuts.Recorder("Grab Text from Clipboard", name: .grabTextFromClipboard)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 380)
        .fixedSize()
    }
}
