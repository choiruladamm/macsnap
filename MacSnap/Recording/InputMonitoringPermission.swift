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

    /// Shows the system prompt (and adds MacSnap to the Input Monitoring list) the first time.
    /// macOS shows that prompt only once, so later presses fall back to opening the Privacy pane.
    static func request() {
        guard !isGranted else { return }
        if !CGRequestListenEventAccess() {
            openSettings()
        }
    }

    static func openSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}
