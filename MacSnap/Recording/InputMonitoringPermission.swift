import AppKit
import ApplicationServices
import CoreGraphics

/// Read-only check for Input Monitoring / Accessibility access used for optional key-down timing.
///
/// Never prompts automatically during recording to avoid permission prompt loops.
enum InputMonitoringPermission {
    static var isGranted: Bool {
        CGPreflightListenEventAccess() || AXIsProcessTrusted()
    }

    static func openSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}
