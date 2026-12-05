import SwiftUI

@main
struct MacSnapApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @Environment(\.openWindow) private var openWindow

    init() {
        SaveFolder.ensureExists()
        ScreenPermission.requestIfNeeded()
    }

    var body: some Scene {
        MenuBarExtra("MacSnap", systemImage: "camera.viewfinder") {
            MenuContent(pinStore: PinStore.shared, onOpenLibrary: openLibrary)
        }

        Window("Library", id: LibraryWindow.id) {
            LibraryView()
        }
        .defaultSize(width: 820, height: 560)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .handlesExternalEvents(matching: [LibraryWindow.id])

        Settings {
            SettingsView()
        }
    }

    private func openLibrary() {
        openWindow(id: LibraryWindow.id)
        NSApplication.shared.activate()
    }
}
