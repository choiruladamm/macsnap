import SwiftUI

/// Root Settings window with toolbar-style General and Shortcuts tabs.
struct SettingsView: View {
    let saveFolder: SaveFolderStore

    @State private var selectedTab = SettingsTab.general

    init(saveFolder: SaveFolderStore = .shared) {
        self.saveFolder = saveFolder
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("General", systemImage: "slider.horizontal.3", value: SettingsTab.general) {
                GeneralSettingsView(saveFolder: saveFolder)
            }

            Tab("Recording", systemImage: "record.circle", value: SettingsTab.recording) {
                RecordingSettingsView()
            }

            Tab("Shortcuts", systemImage: "keyboard", value: SettingsTab.shortcuts) {
                ShortcutsSettingsView()
            }
        }
    }
}
