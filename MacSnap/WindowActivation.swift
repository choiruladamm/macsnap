import AppKit

/// Promotes MacSnap to `.regular` activation policy and activates it when the user opens a standard window
/// (Library, Recording Editor, or Settings), then reverts to `.accessory` once all standard windows close.
///
/// MacSnap runs with `LSUIElement = YES` (`.accessory`), which has no menu bar (`ownsMenuBar == false`)
/// even when active. Switching to `.regular` while standard windows are open gives MacSnap menu bar ownership
/// and reliable keyboard / `⌘`-shortcut routing without affecting non-activating background panels.
@MainActor
enum WindowActivation {
    nonisolated static let libraryWindowID = LibraryWindow.id
    nonisolated static let recordingEditorWindowID = RecordingEditorWindow.id
    nonisolated static let settingsWindowID = "com_apple_SwiftUI_Settings_window"
    private nonisolated static let alternateSettingsWindowID = "com.apple.SwiftUI.Settings"
    private nonisolated static let defaultStandardWindowIDs: Set<String> = [
        libraryWindowID,
        recordingEditorWindowID,
        settingsWindowID,
    ]

    private static let windowLookupAttempts = 10
    private static let activationConfirmAttempts = 3
    private static let retryDelay: Duration = .milliseconds(50)

    private static var knownWindowIDs = defaultStandardWindowIDs
    private static var pendingTasks: [String: (generation: UInt64, task: Task<Void, Never>)] = [:]
    private static var nextGeneration: UInt64 = 0
    private static var closeObserverTask: Task<Void, Never>?

    /// Promotes to `.regular`, requests cooperative activation, runs `open` to present the SwiftUI scene,
    /// then focuses the resulting window and verifies menu bar ownership.
    static func openAndActivate(windowID: String, open: () -> Void) {
        knownWindowIDs.insert(windowID)
        promoteToRegularPolicyIfNeeded()
        NSApplication.shared.activate()
        open()
        scheduleFocus(windowID: windowID)
    }

    /// Promotes to `.regular`, requests cooperative activation, and brings an existing or opening standard window
    /// to the front as key. Used by URL handlers where SwiftUI opens the window via `handlesExternalEvents`.
    static func bringToFront(windowID: String) {
        knownWindowIDs.insert(windowID)
        promoteToRegularPolicyIfNeeded()
        NSApplication.shared.activate()
        scheduleFocus(windowID: windowID)
    }

    /// Returns true if a visible or miniaturized standard window matching `windowID` already exists.
    static func hasWindow(windowID: String) -> Bool {
        matchingWindow(for: windowID, includeHidden: false) != nil
    }

    /// True when a standard window matching `windowID` is actually on screen: visible, not in the Dock,
    /// and on the active Space (a window on another Space or mid-deminiaturize doesn't count yet).
    static func isWindowOnScreen(windowID: String) -> Bool {
        guard let window = matchingWindow(for: windowID, includeHidden: false) else { return false }
        return window.isVisible && !window.isMiniaturized && window.isOnActiveSpace
    }

    /// Pure window-identifier matcher covering SwiftUI's scene ID prefixes and both Settings identifier forms.
    nonisolated static func matchesWindow(identifier: String?, windowID: String) -> Bool {
        guard let identifier, !identifier.isEmpty else { return false }
        if windowID == settingsWindowID || windowID == alternateSettingsWindowID {
            return identifier.contains(settingsWindowID) || identifier.contains(alternateSettingsWindowID)
        }
        return identifier.contains(windowID)
    }

    /// Pure predicate distinguishing MacSnap's standard normal-level windows from floating/non-activating panels.
    nonisolated static func isStandardWindow(
        identifier: String?,
        isNormalLevel: Bool,
        isPanel: Bool,
        knownWindowIDs: Set<String> = defaultStandardWindowIDs
    ) -> Bool {
        guard isNormalLevel, !isPanel else { return false }
        return knownWindowIDs.contains { matchesWindow(identifier: identifier, windowID: $0) }
    }

    /// Pure predicate deciding whether MacSnap can safely drop back to `.accessory` (Dockless / no menu bar).
    nonisolated static func shouldRevertToAccessory(
        otherOpenStandardWindowCount: Int,
        hasPendingActivation: Bool
    ) -> Bool {
        otherOpenStandardWindowCount == 0 && !hasPendingActivation
    }

    private static func promoteToRegularPolicyIfNeeded() {
        installCloseObserverIfNeeded()
        if NSApplication.shared.activationPolicy() != .regular {
            _ = NSApplication.shared.setActivationPolicy(.regular)
        }
    }

    private static func scheduleFocus(windowID: String) {
        pendingTasks[windowID]?.task.cancel()
        nextGeneration &+= 1
        let generation = nextGeneration

        let task = Task {
            defer {
                clearPendingTask(windowID: windowID, generation: generation)
            }

            guard let window = await waitForWindow(windowID: windowID) else {
                if !Task.isCancelled {
                    clearPendingTask(windowID: windowID, generation: generation)
                    revertToAccessoryIfNoStandardWindowsRemain(excluding: nil)
                }
                return
            }

            guard !Task.isCancelled else { return }
            focus(window)

            // `setActivationPolicy(.regular)` propagates to WindowServer asynchronously, and
            // `NSRunningApplication.current.ownsMenuBar` updates on the next main run-loop turn.
            // Re-assert cooperative activation briefly until MacSnap owns the menu bar and key focus.
            for _ in 0..<activationConfirmAttempts {
                if hasActiveMenuBarAndKeyWindow(window) {
                    return
                }
                try? await Task.sleep(for: retryDelay)
                guard !Task.isCancelled else { return }
                guard window.isVisible || window.isMiniaturized else {
                    clearPendingTask(windowID: windowID, generation: generation)
                    revertToAccessoryIfNoStandardWindowsRemain(excluding: nil)
                    return
                }
                if hasActiveMenuBarAndKeyWindow(window) {
                    return
                }
                focus(window)
            }

            // If macOS cooperative activation still refused (for example, triggered from an unyielding
            // background process), keep the requested window visible rather than buried behind other apps.
            if !NSApplication.shared.isActive, window.isVisible || window.isMiniaturized {
                window.orderFrontRegardless()
            }
        }

        pendingTasks[windowID] = (generation, task)
    }

    private static func clearPendingTask(windowID: String, generation: UInt64) {
        if pendingTasks[windowID]?.generation == generation {
            pendingTasks.removeValue(forKey: windowID)
        }
    }

    private static func waitForWindow(windowID: String) async -> NSWindow? {
        // `openWindow` / `openSettings` / `handlesExternalEvents` create or re-show the NSWindow asynchronously.
        for attempt in 0..<windowLookupAttempts {
            if let visible = matchingWindow(for: windowID, includeHidden: false) {
                return visible
            }
            if attempt == windowLookupAttempts - 1 {
                return matchingWindow(for: windowID, includeHidden: true)
            }
            try? await Task.sleep(for: retryDelay)
            guard !Task.isCancelled else { return nil }
        }
        return nil
    }

    private static func focus(_ window: NSWindow) {
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate()
    }

    private static func hasActiveMenuBarAndKeyWindow(_ window: NSWindow) -> Bool {
        NSApplication.shared.isActive
            && NSRunningApplication.current.ownsMenuBar
            && window.isKeyWindow
    }

    private static func matchingWindow(for windowID: String, includeHidden: Bool) -> NSWindow? {
        NSApplication.shared.windows.first { window in
            guard window.level == .normal,
                  !(window is NSPanel),
                  matchesWindow(identifier: window.identifier?.rawValue, windowID: windowID) else {
                return false
            }
            return includeHidden || window.isVisible || window.isMiniaturized
        }
    }

    private static func isStandardWindow(_ window: NSWindow) -> Bool {
        isStandardWindow(
            identifier: window.identifier?.rawValue,
            isNormalLevel: window.level == .normal,
            isPanel: window is NSPanel,
            knownWindowIDs: knownWindowIDs
        )
    }

    private static func installCloseObserverIfNeeded() {
        guard closeObserverTask == nil else { return }
        // Runs only while `.regular` is active; cancelled once the last standard window closes (zero idle overhead).
        closeObserverTask = Task {
            for await notification in NotificationCenter.default.notifications(named: NSWindow.willCloseNotification) {
                guard !Task.isCancelled else { break }
                guard let closingWindow = notification.object as? NSWindow,
                      isStandardWindow(closingWindow) else {
                    continue
                }
                if revertToAccessoryIfNoStandardWindowsRemain(excluding: closingWindow) {
                    break
                }
            }
        }
    }

    private static func removeCloseObserver() {
        closeObserverTask?.cancel()
        closeObserverTask = nil
    }

    @discardableResult
    private static func revertToAccessoryIfNoStandardWindowsRemain(excluding closingWindow: NSWindow?) -> Bool {
        let otherOpenCount = NSApplication.shared.windows.count { window in
            window !== closingWindow
                && isStandardWindow(window)
                && (window.isVisible || window.isMiniaturized)
        }
        guard shouldRevertToAccessory(
            otherOpenStandardWindowCount: otherOpenCount,
            hasPendingActivation: !pendingTasks.isEmpty
        ) else {
            return false
        }
        removeCloseObserver()
        if NSApplication.shared.activationPolicy() != .accessory {
            _ = NSApplication.shared.setActivationPolicy(.accessory)
        }
        return true
    }
}
