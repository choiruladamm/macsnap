import AppKit

/// Brings a SwiftUI scene window in front of other apps after it opens.
///
/// A menu bar app's `NSApplication.activate()` is cooperative (macOS 14+) and can be refused, which left
/// a freshly opened Library or Editor window behind the frontmost app. Ordering the window front
/// regardless keeps it visible even when activation is refused.
@MainActor
enum WindowActivation {
    static let settingsWindowID = "com_apple_SwiftUI_Settings_window"

    static func bringToFront(windowID: String) {
        NSApplication.shared.activate()
        Task { @MainActor in
            // `openWindow` creates the window asynchronously; wait up to ~0.5 s for it to exist.
            for _ in 0..<10 {
                if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.contains(windowID) == true }) {
                    window.makeKeyAndOrderFront(nil)
                    window.orderFrontRegardless()
                    NSApplication.shared.activate()
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
}
