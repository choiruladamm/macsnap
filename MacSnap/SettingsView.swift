import SwiftUI

/// Root Settings window with toolbar-style General and Shortcuts tabs.
struct SettingsView: View {
    @State private var selectedTab = SettingsTab.general

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("General", systemImage: "slider.horizontal.3", value: SettingsTab.general) {
                GeneralSettingsView()
            }

            Tab("Shortcuts", systemImage: "keyboard", value: SettingsTab.shortcuts) {
                ShortcutsSettingsView()
            }
        }
    }
}
