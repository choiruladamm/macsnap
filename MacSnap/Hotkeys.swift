import AppKit
import KeyboardShortcuts

enum Hotkeys {
    private static let alwaysEnabledNames: [KeyboardShortcuts.Name] = [
        .captureArea, .captureWindow, .captureScreen,
        .recordArea, .recordWindow, .recordScreen,
        .grabText, .grabTextFromClipboard,
        .pinLastCapture, .closeAllPins,
        .toggleShelf,
    ]

    private static let allNames: [KeyboardShortcuts.Name] = alwaysEnabledNames + [.stopRecording]

    private static var menuGeneration = 0
    private static var isMenuOpen = false
    private static var isStopRecordingEnabled = false

    static func register() {
        KeyboardShortcuts.onKeyUp(for: .captureArea) {
            Task { await Screenshot.capture(.area) }
        }
        KeyboardShortcuts.onKeyUp(for: .captureWindow) {
            Task { await Screenshot.capture(.window) }
        }
        KeyboardShortcuts.onKeyUp(for: .captureScreen) {
            Task { await Screenshot.capture(.screen) }
        }
        KeyboardShortcuts.onKeyUp(for: .recordArea) {
            Task { await RecordingCoordinator.shared.start(.area) }
        }
        KeyboardShortcuts.onKeyUp(for: .recordWindow) {
            Task { await RecordingCoordinator.shared.start(.window) }
        }
        KeyboardShortcuts.onKeyUp(for: .recordScreen) {
            Task { await RecordingCoordinator.shared.start(.screen) }
        }
        // Keep Stop Recording unregistered globally while idle; enable it only during active recording.
        KeyboardShortcuts.disable(.stopRecording)
        KeyboardShortcuts.onKeyUp(for: .stopRecording) {
            Task { await RecordingCoordinator.shared.stop() }
        }
        KeyboardShortcuts.onKeyUp(for: .grabText) {
            Task { await GrabText.fromArea() }
        }
        KeyboardShortcuts.onKeyUp(for: .grabTextFromClipboard) {
            Task { await GrabText.fromClipboard() }
        }
        KeyboardShortcuts.onKeyUp(for: .pinLastCapture) {
            PinPanel.showLastCapture()
        }
        KeyboardShortcuts.onKeyUp(for: .closeAllPins) {
            PinPanel.closeAll()
        }
        KeyboardShortcuts.onKeyUp(for: .toggleShelf) {
            ShelfPanel.toggle()
        }
        RecordingCoordinator.shared.setStopRecordingHotkeyHandler { enabled in
            setStopRecordingEnabled(enabled)
        }
        pauseWhileMenusAreOpen()
    }

    static func setStopRecordingEnabled(_ enabled: Bool) {
        isStopRecordingEnabled = enabled
        if enabled, !isMenuOpen {
            KeyboardShortcuts.enable(.stopRecording)
        } else {
            KeyboardShortcuts.disable(.stopRecording)
        }
    }

    /// Menu items show these shortcuts as key equivalents, so while a menu is open the item fires.
    /// Pause the global hotkeys meanwhile so one key press doesn't run the action twice.
    private static func pauseWhileMenusAreOpen() {
        Task {
            for await _ in NotificationCenter.default.notifications(named: NSMenu.didBeginTrackingNotification) {
                menuGeneration += 1
                isMenuOpen = true
                KeyboardShortcuts.disable(allNames)
            }
        }
        Task {
            for await _ in NotificationCenter.default.notifications(named: NSMenu.didEndTrackingNotification) {
                // The key-up of the press that closed the menu arrives after tracking ends.
                let generation = menuGeneration
                try? await Task.sleep(for: .milliseconds(400))
                // Skip if another menu opened meanwhile; its end will re-enable.
                if generation == menuGeneration {
                    isMenuOpen = false
                    KeyboardShortcuts.enable(alwaysEnabledNames)
                    if isStopRecordingEnabled {
                        KeyboardShortcuts.enable(.stopRecording)
                    }
                }
            }
        }
    }
}
