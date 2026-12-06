import AppKit
import CoreGraphics

/// Input Monitoring access used for optional key-down timing during recordings.
///
/// Key timing is captured with a listen-only `CGEventTap`, which is gated by Input Monitoring
/// (`CGPreflightListenEventAccess` / `CGRequestListenEventAccess`), not by Accessibility.
/// MacSnap only requests access when the user presses "Allow…" in Settings; recording start
/// only re-checks the current state and never prompts.
enum InputMonitoringPermission {
    static var isGranted: Bool {
        CGPreflightListenEventAccess()
    }

    /// Shows the system prompt and adds MacSnap to the Input Monitoring list.
    /// The return value is ignored on purpose: it can be `false` while the prompt is still on
    /// screen, so the Settings row offers "Open Input Monitoring…" on later presses instead.
    static func request() {
        guard !isGranted else { return }
        _ = CGRequestListenEventAccess()
    }

    static func openSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}
