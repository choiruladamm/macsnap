import AppKit
import CoreGraphics

enum ScreenPermission {
    static var isGranted: Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Shows the system prompt on first launch and adds the app to the Screen Recording list.
    /// Later launches without access send the user straight to System Settings.
    static func requestIfNeeded() {
        guard !isGranted else { return }
        let askedKey = "didRequestScreenCapture"
        if UserDefaults.standard.bool(forKey: askedKey) {
            openSettings()
        } else {
            UserDefaults.standard.set(true, forKey: askedKey)
            CGRequestScreenCaptureAccess()
        }
    }

    static func openSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}
