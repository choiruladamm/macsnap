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
        MenuBarExtra {
            MenuContent(
                pinStore: PinStore.shared,
                shelfStore: ShelfStore.shared,
                recentCaptures: RecentCapturesStore.shared,
                recordingStore: RecordingCoordinator.shared,
                onOpenLibrary: openLibrary
            )
            .labelStyle(.titleAndIcon)
        } label: {
            MenuBarLabel(recordingStore: RecordingCoordinator.shared)
        }

        Window("Library", id: LibraryWindow.id) {
            LibraryView(pinStore: PinStore.shared, saveFolder: SaveFolderStore.shared)
        }
        .defaultSize(width: LibraryLayout.defaultWindowWidth, height: LibraryLayout.defaultWindowHeight)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .handlesExternalEvents(matching: [LibraryWindow.id])

        Settings {
            SettingsView(saveFolder: SaveFolderStore.shared)
        }
    }

    private func openLibrary() {
        openWindow(id: LibraryWindow.id)
        NSApplication.shared.activate()
    }
}
