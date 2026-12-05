import SwiftUI

struct MenuContent: View {
    var body: some View {
        if !ScreenPermission.isGranted {
            Button("Grant Screen Recording Access…", action: ScreenPermission.openSettings)
            Divider()
        }

        Button("Capture Area") { capture(.area) }
        Button("Capture Window") { capture(.window) }
        Button("Capture Screen") { capture(.screen) }

        Divider()

        Button("Grab Text") { Task { await GrabText.fromArea() } }
        Button("Grab Text from Clipboard") { Task { await GrabText.fromClipboard() } }

        Divider()

        Button("Open Save Folder") {
            NSWorkspace.shared.open(SaveFolder.url)
        }

        Divider()

        Button("Quit MacSnap") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    private func capture(_ mode: CaptureMode) {
        Task { await Screenshot.capture(mode) }
    }
}
