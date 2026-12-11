import AppKit
import ApplicationServices

/// Accessibility access used for optional element- and caret-aware auto-zoom (#130).
///
/// MacSnap only requests access when the user presses "Allow…" in Settings; recording start only
/// re-checks the current state and never prompts. Without it, recordings simply carry no element data.
enum AccessibilityPermission {
    static var isGranted: Bool {
        AXIsProcessTrusted()
    }

    /// Shows the system prompt and adds MacSnap to the Accessibility list.
    static func request() {
        guard !isGranted else { return }
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func openSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}
