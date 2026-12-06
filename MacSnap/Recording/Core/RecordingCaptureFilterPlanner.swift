import CoreGraphics
import Foundation

/// Pure decision engine for ScreenCaptureKit display-backed capture filters (screen and area modes).
///
/// Keeps MacSnap's own process excluded except its normal-level windows, optionally excludes Notification Center by application
/// (covering current and future banners), and optionally excludes Finder's desktop icon windows
/// via `exceptingWindows` without touching Finder preferences or hiding normal Finder windows.
nonisolated enum RecordingCaptureFilterPlanner {
    static let notificationCenterBundleID = "com.apple.notificationcenterui"
    static let finderBundleID = "com.apple.finder"
    static let desktopIconWindowLevel = Int(CGWindowLevelForKey(.desktopIconWindow))
    static let normalWindowLevel = Int(CGWindowLevelForKey(.normalWindow))

    /// Returns true for Finder's desktop icon window(s), leaving regular Finder windows untouched.
    static func isFinderDesktopWindow(_ window: RecordingCaptureWindowDescriptor) -> Bool {
        window.ownerBundleIdentifier == finderBundleID && window.windowLayer == desktopIconWindowLevel
    }

    /// True for MacSnap's own normal-level windows (Editor, Library, Settings); chrome panels sit above normal level.
    static func isOwnRecordableWindow(_ window: RecordingCaptureWindowDescriptor, ownProcessID: pid_t) -> Bool {
        window.ownerProcessID == ownProcessID && window.windowLayer == normalWindowLevel
    }

    /// Computes which applications and individual windows to exclude for a display or area capture.
    static func select(
        applications: [RecordingCaptureAppDescriptor],
        windows: [RecordingCaptureWindowDescriptor],
        ownProcessID: pid_t,
        options: RecordingCaptureFilterOptions
    ) -> RecordingCaptureFilterSelection {
        var excludedPIDs: [pid_t] = []
        var seenExcludedPIDs: Set<pid_t> = []
        var excludesOwnApplication = false

        for app in applications {
            if app.processID == ownProcessID {
                excludesOwnApplication = true
                if seenExcludedPIDs.insert(app.processID).inserted {
                    excludedPIDs.append(app.processID)
                }
            } else if options.hideNotifications, app.bundleIdentifier == notificationCenterBundleID {
                if seenExcludedPIDs.insert(app.processID).inserted {
                    excludedPIDs.append(app.processID)
                }
            }
        }

        var exceptedWindowIDs: [CGWindowID] = []
        var seenWindowIDs: Set<CGWindowID> = []
        // MacSnap is excluded as an app so its recording chrome (toolbar, HUD, countdown, border, cards,
        // all above normal level) never shows up. Its normal-level windows (Editor, Library, Settings)
        // are excepted back in so people can record themselves using MacSnap.
        if excludesOwnApplication {
            for window in windows where isOwnRecordableWindow(window, ownProcessID: ownProcessID) {
                if seenWindowIDs.insert(window.windowID).inserted {
                    exceptedWindowIDs.append(window.windowID)
                }
            }
        }
        if options.hideDesktopIcons {
            for window in windows where isFinderDesktopWindow(window) {
                // Only add windows whose owning app is NOT already excluded (otherwise exceptingWindows would include them).
                if let ownerPID = window.ownerProcessID, seenExcludedPIDs.contains(ownerPID) {
                    continue
                }
                if seenWindowIDs.insert(window.windowID).inserted {
                    exceptedWindowIDs.append(window.windowID)
                }
            }
        }

        return RecordingCaptureFilterSelection(
            excludedApplicationProcessIDs: excludedPIDs,
            exceptedWindowIDs: exceptedWindowIDs,
            excludesOwnApplication: excludesOwnApplication
        )
    }
}
