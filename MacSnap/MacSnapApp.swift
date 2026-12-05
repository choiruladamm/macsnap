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
            MenuContent(pinStore: PinStore.shared)
        }
        .onChange(of: appDelegate.libraryOpenRequest) {
            openLibrary()
        }

        Window("Library", id: LibraryWindow.id) {
            LibraryView(openRequest: appDelegate.libraryOpenRequest)
        }
        .defaultSize(width: 820, height: 560)
        .defaultLaunchBehavior(.suppressed)

        Settings {
            SettingsView()
        }
    }

    private func openLibrary() {
        openWindow(id: LibraryWindow.id)
        NSApplication.shared.activate()
    }
}
