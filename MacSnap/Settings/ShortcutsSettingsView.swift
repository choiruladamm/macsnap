import KeyboardShortcuts
import SwiftUI

/// Shortcuts settings tab grouping global keyboard shortcut recorders by feature.
struct ShortcutsSettingsView: View {
    var body: some View {
        Form {
            Section("Capture") {
                KeyboardShortcuts.Recorder("Capture Area", name: .captureArea)
                KeyboardShortcuts.Recorder("Capture Window", name: .captureWindow)
                KeyboardShortcuts.Recorder("Capture Screen", name: .captureScreen)
            }

            Section("Recording") {
                KeyboardShortcuts.Recorder("Record…", name: .openRecordingToolbar)
                KeyboardShortcuts.Recorder("Record Area", name: .recordArea)
                KeyboardShortcuts.Recorder("Record Window", name: .recordWindow)
                KeyboardShortcuts.Recorder("Record Screen", name: .recordScreen)
                KeyboardShortcuts.Recorder("Stop Recording", name: .stopRecording)
                KeyboardShortcuts.Recorder("Show/Hide Recording Controls", name: .toggleRecordingControls)
            }

            Section("Text") {
                KeyboardShortcuts.Recorder("Grab Text", name: .grabText)
                KeyboardShortcuts.Recorder("Text from Clipboard", name: .grabTextFromClipboard)
            }

            Section("Pins") {
                KeyboardShortcuts.Recorder("Pin Last Capture", name: .pinLastCapture)
                KeyboardShortcuts.Recorder("Close All Pins", name: .closeAllPins)
            }

            Section("Shelf") {
                KeyboardShortcuts.Recorder("Toggle Shelf", name: .toggleShelf)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: SettingsLayout.windowWidth)
        .fixedSize(horizontal: false, vertical: true)
    }
}
