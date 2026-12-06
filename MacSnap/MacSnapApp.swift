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
            .onAppear {
                RecordingEditorCoordinator.shared.registerWindowOpener(openRecordingEditor)
            }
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

        Window("Recording Editor", id: RecordingEditorWindow.id) {
            RecordingEditorView(coordinator: RecordingEditorCoordinator.shared)
        }
        .defaultSize(
            width: RecordingEditorWindow.defaultWindowWidth,
            height: RecordingEditorWindow.defaultWindowHeight
        )
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .handlesExternalEvents(matching: [RecordingEditorWindow.id, RecordingEditorWindow.editLastHost])
        .commands {
            CommandGroup(after: .pasteboard) {
                RecordingEditorDeleteCommand()
            }
        }

        Settings {
            SettingsView(saveFolder: SaveFolderStore.shared)
        }
    }

    private func openLibrary() {
        openWindow(id: LibraryWindow.id)
        WindowActivation.bringToFront(windowID: LibraryWindow.id)
    }

    private func openRecordingEditor() {
        openWindow(id: RecordingEditorWindow.id)
        WindowActivation.bringToFront(windowID: RecordingEditorWindow.id)
    }
}
