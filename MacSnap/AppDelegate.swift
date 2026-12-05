import AppKit

/// Handles `macsnap://<command>` URLs, e.g. `open macsnap://capture-area`.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            switch url.host() {
            case "capture-area": Task { await Screenshot.capture(.area) }
            case "capture-window": Task { await Screenshot.capture(.window) }
            case "capture-screen": Task { await Screenshot.capture(.screen) }
            default: print("MacSnap: unknown URL \(url)")
            }
        }
    }
}
