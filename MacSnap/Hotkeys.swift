import KeyboardShortcuts

enum Hotkeys {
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
    }
}
