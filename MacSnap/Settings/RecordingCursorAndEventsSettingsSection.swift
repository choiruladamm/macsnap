import SwiftUI

/// Cursor, typing-timing permission, and optional privacy-first keyboard-shortcut overlay controls
/// inside Settings → Recording.
struct RecordingCursorAndEventsSettingsSection: View {
    @AppStorage(AppPreferences.recordingCursorSizeKey)
    private var cursorSizeRawValue = AppPreferences.defaultRecordingCursorSize.rawValue

    @AppStorage(AppPreferences.recordingClickHighlightKey)
    private var clickHighlight = AppPreferences.defaultRecordingClickHighlight

    @AppStorage(AppPreferences.recordingHideIdleCursorKey)
    private var hideIdleCursor = AppPreferences.defaultRecordingHideIdleCursor

    @AppStorage(AppPreferences.recordingShowKeyboardShortcutsKey)
    private var showKeyboardShortcuts = AppPreferences.defaultRecordingShowKeyboardShortcuts

    let hasInputMonitoring: Bool
    let requestedInputMonitoring: Bool
    let onRequestInputMonitoring: () -> Void
    var onOpenInputMonitoringSettings: () -> Void = { InputMonitoringPermission.openSettings() }
    var hasAccessibility = false
    var requestedAccessibility = false
    var onRequestAccessibility: () -> Void = {}
    var onOpenAccessibilitySettings: () -> Void = { AccessibilityPermission.openSettings() }

    var body: some View {
        Section("Cursor & Events") {
            Picker("Cursor size", selection: $cursorSizeRawValue) {
                ForEach(RecordingCursorSize.allCases) { size in
                    Text(size.title).tag(size.rawValue)
                }
            }
            .pickerStyle(.segmented)

            Toggle(isOn: $clickHighlight) {
                Text("Show click highlight")
                Text("Draw an animated ripple around mouse clicks")
            }

            Toggle(isOn: $hideIdleCursor) {
                Text("Hide cursor when idle")
                Text("Fade out the redrawn pointer when the mouse stops moving")
            }

            LabeledContent {
                if hasInputMonitoring {
                    Label("Enabled", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                } else if requestedInputMonitoring {
                    Button("Open Input Monitoring…", action: onOpenInputMonitoringSettings)
                } else {
                    Button("Allow…", action: onRequestInputMonitoring)
                        .accessibilityLabel("Allow typing timing")
                }
            } label: {
                Text("Typing timing (optional)")
                Text("Lets auto-zoom follow the text you type. Only key-press timing is recorded, never what you type.")
                if requestedInputMonitoring && !hasInputMonitoring {
                    Text("Switch on MacSnap in Privacy & Security → Input Monitoring. If it stays off here, quit and reopen MacSnap.")
                }
            }

            LabeledContent {
                if hasAccessibility {
                    Label("Enabled", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                } else if requestedAccessibility {
                    Button("Open Accessibility…", action: onOpenAccessibilitySettings)
                } else {
                    Button("Allow…", action: onRequestAccessibility)
                        .accessibilityLabel("Allow element-aware zoom")
                }
            } label: {
                Text("Element-aware zoom (optional)")
                Text("Lets auto-zoom frame the button or field you click and the text cursor while you type. Only their position, size and kind are recorded, never their names or contents.")
                if requestedAccessibility && !hasAccessibility {
                    Text("Switch on MacSnap in Privacy & Security → Accessibility. If it stays off here, quit and reopen MacSnap.")
                }
            }

            Toggle(isOn: $showKeyboardShortcuts) {
                Text("Show keyboard shortcuts in recordings")
                Text("Shows ⌘/⌃ shortcuts and navigation keys in exports. Plain typing, Option characters, bare Delete, and password fields are never recorded.")
                if showKeyboardShortcuts && !hasInputMonitoring {
                    Text("Requires Input Monitoring permission above.")
                }
            }
            .accessibilityLabel("Show keyboard shortcuts in recordings")
        }
    }
}
