import KeyboardShortcuts
import SwiftUI

struct MenuContent: View {
    let pinStore: PinStore
    let recentCaptures: RecentCapturesStore
    let onOpenLibrary: () -> Void

    @Environment(\.openSettings) private var openSettings

    var body: some View {
        if !ScreenPermission.isGranted {
            Button("Grant Screen Recording Access…", systemImage: "lock.shield", action: ScreenPermission.openSettings)
            Divider()
        }

        RecentCapturesSubmenu(store: recentCaptures, onOpenLibrary: onOpenLibrary)

        Divider()

        Button("Capture Area", systemImage: "crop", action: captureArea)
            .globalKeyboardShortcut(.captureArea)
        Button("Capture Window", systemImage: "macwindow", action: captureWindow)
            .globalKeyboardShortcut(.captureWindow)
        Button("Capture Screen", systemImage: "display", action: captureScreen)
            .globalKeyboardShortcut(.captureScreen)

        Divider()

        Button("Grab Text", systemImage: "text.viewfinder", action: grabText)
            .globalKeyboardShortcut(.grabText)
        Button("Text from Clipboard", systemImage: "doc.on.clipboard", action: grabTextFromClipboard)
            .globalKeyboardShortcut(.grabTextFromClipboard)

        Divider()

        Button("Pin Last Capture", systemImage: "pin", action: PinPanel.showLastCapture)
            .globalKeyboardShortcut(.pinLastCapture)
        Button(closeAllPinsTitle, systemImage: "xmark", action: PinPanel.closeAll)
            .globalKeyboardShortcut(.closeAllPins)
            .disabled(pinStore.count == 0)

        Divider()

        Button("Library…", systemImage: "photo.on.rectangle", action: onOpenLibrary)
        Button("Open Save Folder", systemImage: "folder", action: openSaveFolder)
        Button("Settings…", systemImage: "gearshape", action: openSettingsWindow)
            .keyboardShortcut(",")

        Divider()

        Button("Quit MacSnap", systemImage: "power", action: quitApp)
            .keyboardShortcut("q")
    }

    private var closeAllPinsTitle: String {
        pinStore.count > 0 ? "Close All Pins (\(pinStore.count))" : "Close All Pins"
    }

    private func captureArea() {
        Task { await Screenshot.capture(.area) }
    }

    private func captureWindow() {
        Task { await Screenshot.capture(.window) }
    }

    private func captureScreen() {
        Task { await Screenshot.capture(.screen) }
    }

    private func grabText() {
        Task { await GrabText.fromArea() }
    }

    private func grabTextFromClipboard() {
        Task { await GrabText.fromClipboard() }
    }

    private func openSaveFolder() {
        NSWorkspace.shared.open(SaveFolder.resolveURL())
    }

    private func openSettingsWindow() {
        openSettings()
        NSApplication.shared.activate()
    }

    private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}
