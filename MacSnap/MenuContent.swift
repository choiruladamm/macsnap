import SwiftUI

struct MenuContent: View {
    var body: some View {
        if !ScreenPermission.isGranted {
            Button("Grant Screen Recording Access…", action: ScreenPermission.openSettings)
            Divider()
        }

        Button("Open Save Folder") {
            NSWorkspace.shared.open(SaveFolder.url)
        }

        Divider()

        Button("Quit MacSnap") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
