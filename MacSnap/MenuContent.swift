import SwiftUI

struct MenuContent: View {
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if !ScreenPermission.isGranted {
            Button("Grant Screen Recording Access…", action: ScreenPermission.openSettings)
            Divider()
        }

        Button("Capture Area") { capture(.area) }
        Button("Capture Window") { capture(.window) }
        Button("Capture Screen") { capture(.screen) }

        Divider()

        Button("Pin Last Capture", action: PinPanel.showLastCapture)

        Divider()

        Button("Grab Text") { Task { await GrabText.fromArea() } }
        Button("Grab Text from Clipboard") { Task { await GrabText.fromClipboard() } }

        Divider()

        Button("Library…", action: openLibrary)

        Button("Open Save Folder") {
            NSWorkspace.shared.open(SaveFolder.url)
        }

        Button("Settings…") {
            openSettings()
            NSApplication.shared.activate()
        }
        .keyboardShortcut(",")

        Divider()

        Button("Quit MacSnap") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    private func capture(_ mode: CaptureMode) {
        Task { await Screenshot.capture(mode) }
    }

    private func openLibrary() {
        openWindow(id: LibraryWindow.id)
        NSApplication.shared.activate()
    }
}
