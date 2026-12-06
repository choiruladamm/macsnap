import AppKit
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var isAwaitingRecordingTermination = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        Notifier.registerCategories(on: center)
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        SaveFolderStore.shared.postPendingFallbackNotificationIfNeeded()
        Hotkeys.register()
        RecentCapturesStore.shared.startObserving()
        let saveFolderURL = SaveFolderStore.shared.url
        Task { @concurrent in
            RecordingExportTempCleanup.removeStaleFiles(in: saveFolderURL)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isAwaitingRecordingTermination {
            return .terminateLater
        }
        guard RecordingCoordinator.shared.needsAsyncTerminationCleanup else {
            RecordingCoordinator.shared.stopImmediatelyForTermination()
            return .terminateNow
        }
        isAwaitingRecordingTermination = true
        Task {
            // Longer than ScreenRecordingSession.finishTimeout (5 s) so events.json is written after a slow finalize.
            await RecordingCoordinator.shared.finishForTermination(timeout: .seconds(8))
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        RecordingCoordinator.shared.stopImmediatelyForTermination()
    }

    /// Handles `macsnap://<command>` URLs, e.g. `open macsnap://capture-area`.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            switch url.host() {
            case "capture-area": Task { await Screenshot.capture(.area) }
            case "capture-window": Task { await Screenshot.capture(.window) }
            case "capture-screen": Task { await Screenshot.capture(.screen) }
            case "record": RecordingCoordinator.shared.openToolbar()
            case "record-area": Task { await RecordingCoordinator.shared.start(.area) }
            case "record-window": Task { await RecordingCoordinator.shared.start(.window) }
            case "record-screen": Task { await RecordingCoordinator.shared.start(.screen) }
            case "stop-recording": Task { await RecordingCoordinator.shared.stop() }
            case "export-last-recording":
                RecordingPostStopController.shared.presentLatestRecordingInSaveFolder(autoStartExport: true)
            case "show-last-recording": RecordingPostStopController.shared.presentLatestRecordingInSaveFolder()
            case RecordingEditorWindow.editLastHost:
                RecordingEditorCoordinator.shared.prepareLatestRecordingInSaveFolder()
                WindowActivation.bringToFront(windowID: RecordingEditorWindow.id)
            case RecordingEditorWindow.id:
                WindowActivation.bringToFront(windowID: RecordingEditorWindow.id)
            case "grab-text": Task { await GrabText.fromArea() }
            case "grab-text-clipboard": Task { await GrabText.fromClipboard() }
            case "pin-last": PinPanel.showLastCapture()
            case "close-pins": PinPanel.closeAll()
            case "shelf": ShelfPanel.toggle()
            case "library":
                SaveFolderStore.shared.refresh(postNotification: true)
                WindowActivation.bringToFront(windowID: LibraryWindow.id)
            default: print("MacSnap: unknown URL \(url)")
            }
        }
    }

    /// A menu bar app counts as frontmost, so ask for banners explicitly.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    /// Opens the barcode URL when the user chooses the "Open" action or clicks the banner.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == Notifier.openActionIdentifier
            || response.actionIdentifier == UNNotificationDefaultActionIdentifier,
            let urlString = response.notification.request.content.userInfo[Notifier.urlUserInfoKey] as? String,
            let url = BarcodeReader.webURL(from: urlString)
        else { return }
        await MainActor.run {
            _ = NSWorkspace.shared.open(url)
        }
    }
}
