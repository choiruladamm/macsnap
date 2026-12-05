import SwiftUI

@main
struct MacSnapApp: App {
    init() {
        SaveFolder.ensureExists()
        ScreenPermission.requestIfNeeded()
    }

    var body: some Scene {
        MenuBarExtra("MacSnap", systemImage: "camera.viewfinder") {
            MenuContent()
        }
    }
}
