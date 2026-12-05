import SwiftUI

@main
struct MacSnapApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    init() {
        SaveFolder.ensureExists()
        ScreenPermission.requestIfNeeded()
    }

    var body: some Scene {
        MenuBarExtra("MacSnap", systemImage: "camera.viewfinder") {
            MenuContent()
        }

        Settings {
            SettingsView()
        }
    }
}
