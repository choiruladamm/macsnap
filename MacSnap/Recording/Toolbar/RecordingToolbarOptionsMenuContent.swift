import SwiftUI

/// Native menu content for the recording toolbar's options menu with live checkmarks.
struct RecordingToolbarOptionsMenuContent: View {
    static let showHUDTitle = "Show Recording HUD"
    static let keyboardShortcutsSubtitle = "⌘/⌃ & navigation keys only — never plain typing."

    let zoomStyle: ZoomStyle
    let showRecordingHUD: Bool
    let hideNotifications: Bool
    let hideDesktopIcons: Bool
    let showKeyboardShortcuts: Bool
    let onSelectZoomStyle: (ZoomStyle) -> Void
    let onToggleShowRecordingHUD: () -> Void
    let onToggleHideNotifications: () -> Void
    let onToggleHideDesktopIcons: () -> Void
    let onToggleShowKeyboardShortcuts: () -> Void

    var body: some View {
        Picker("Auto-Zoom Style", selection: zoomStyleBinding) {
            ForEach(ZoomStyle.allCases) { style in
                Text(style.title)
                    .tag(style)
            }
        }
        .pickerStyle(.inline)

        Toggle(Self.showHUDTitle, isOn: showRecordingHUDBinding)

        Divider()

        Toggle("Hide Notifications", isOn: hideNotificationsBinding)
        Toggle("Hide Desktop Icons", isOn: hideDesktopIconsBinding)

        Section("Keyboard Shortcuts") {
            Toggle(isOn: showKeyboardShortcutsBinding) {
                Text("Show Keyboard Shortcuts in Recordings")
                Text(Self.keyboardShortcutsSubtitle)
            }
            .accessibilityLabel("Show keyboard shortcuts in recordings")
            .accessibilityValue(showKeyboardShortcuts ? "On" : "Off")
            .accessibilityHint("Records Command or Control shortcuts and navigation keys only. Plain typing, Option characters, bare Delete, and password fields are never recorded.")
        }
    }

    private var zoomStyleBinding: Binding<ZoomStyle> {
        Binding(
            get: { zoomStyle },
            set: { onSelectZoomStyle($0) }
        )
    }

    private var showRecordingHUDBinding: Binding<Bool> {
        Binding(
            get: { showRecordingHUD },
            set: { newValue in
                if newValue != showRecordingHUD {
                    onToggleShowRecordingHUD()
                }
            }
        )
    }

    private var hideNotificationsBinding: Binding<Bool> {
        Binding(
            get: { hideNotifications },
            set: { newValue in
                if newValue != hideNotifications {
                    onToggleHideNotifications()
                }
            }
        )
    }

    private var hideDesktopIconsBinding: Binding<Bool> {
        Binding(
            get: { hideDesktopIcons },
            set: { newValue in
                if newValue != hideDesktopIcons {
                    onToggleHideDesktopIcons()
                }
            }
        )
    }

    private var showKeyboardShortcutsBinding: Binding<Bool> {
        Binding(
            get: { showKeyboardShortcuts },
            set: { newValue in
                if newValue != showKeyboardShortcuts {
                    onToggleShowKeyboardShortcuts()
                }
            }
        )
    }
}
