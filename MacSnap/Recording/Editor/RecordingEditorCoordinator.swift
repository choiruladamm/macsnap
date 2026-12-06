import AppKit
import Foundation
import Observation

/// Coordinates opening the Recording Editor window from post-stop, Library, or `macsnap://edit-last-recording`.
@Observable
final class RecordingEditorCoordinator {
    static let shared = RecordingEditorCoordinator()

    private(set) var activeMasterVideoURL: URL?
    private(set) var openRequestID = UUID()
    private(set) var isEditorOpen = false
    private(set) var canReuseActiveSession = false
    private(set) var isExporting = false
    private(set) var pendingSwitchMasterVideoURL: URL?

    @ObservationIgnored private var windowOpener: (() -> Void)?
    @ObservationIgnored private var libraryObserverTokens: [any NSObjectProtocol] = []

    init(observeLibraryNotifications: Bool = true) {
        if observeLibraryNotifications {
            startObservingLibraryChanges()
        }
    }

    var pendingSwitchDisplayTitle: String? {
        guard let url = pendingSwitchMasterVideoURL else { return nil }
        return LibraryCaptureTitleFormatter.recordingTitle(forFileName: url.lastPathComponent)
            ?? url.deletingPathExtension().lastPathComponent
    }

    private func startObservingLibraryChanges() {
        let center = NotificationCenter.default
        let renameToken = center.addObserver(
            forName: LibraryFileOperations.didRenameCaptureNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let oldURL = notification.userInfo?[LibraryFileOperations.oldURLUserInfoKey] as? URL
            let newURL = notification.userInfo?[LibraryFileOperations.newURLUserInfoKey] as? URL
            MainActor.assumeIsolated {
                guard let self, let oldURL, let newURL else { return }
                if let active = self.activeMasterVideoURL,
                   RecordingEditorOpenDecision.isSameFile(active, oldURL) {
                    self.activeMasterVideoURL = newURL
                }
                if let pending = self.pendingSwitchMasterVideoURL,
                   RecordingEditorOpenDecision.isSameFile(pending, oldURL) {
                    self.pendingSwitchMasterVideoURL = newURL
                }
            }
        }
        let trashToken = center.addObserver(
            forName: LibraryFileOperations.didTrashCapturesNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let trashedURLs = notification.userInfo?[LibraryFileOperations.trashedURLsUserInfoKey] as? [URL]
            MainActor.assumeIsolated {
                guard let self, let trashedURLs else { return }
                if let active = self.activeMasterVideoURL,
                   trashedURLs.contains(where: { RecordingEditorOpenDecision.isSameFile($0, active) }) {
                    self.activeMasterVideoURL = nil
                    self.canReuseActiveSession = false
                }
                if let pending = self.pendingSwitchMasterVideoURL,
                   trashedURLs.contains(where: { RecordingEditorOpenDecision.isSameFile($0, pending) }) {
                    self.pendingSwitchMasterVideoURL = nil
                }
            }
        }
        libraryObserverTokens = [renameToken, trashToken]
    }

    func registerWindowOpener(_ opener: @escaping () -> Void) {
        windowOpener = opener
    }

    func setEditorOpen(_ open: Bool) {
        isEditorOpen = open
        if !open {
            canReuseActiveSession = false
            isExporting = false
            pendingSwitchMasterVideoURL = nil
        }
    }

    func setCanReuseActiveSession(_ canReuse: Bool) {
        canReuseActiveSession = canReuse
    }

    func setExporting(_ exporting: Bool) {
        isExporting = exporting
    }

    func cancelPendingSwitch() {
        pendingSwitchMasterVideoURL = nil
    }

    func confirmPendingSwitch() {
        guard let nextURL = pendingSwitchMasterVideoURL else { return }
        pendingSwitchMasterVideoURL = nil
        isExporting = false
        activeMasterVideoURL = nextURL
        openRequestID = UUID()
    }

    /// Stages `masterVideoURL` as the editor's active target before opening the SwiftUI window scene.
    /// Re-opening the currently loaded recording preserves its playhead and selection; opening a different
    /// recording while an export is running stages a confirmation prompt instead of cancelling immediately.
    @discardableResult
    func prepare(masterVideoURL: URL) -> RecordingEditorOpenDecision {
        let decision = RecordingEditorOpenDecision.resolve(
            requestedURL: masterVideoURL,
            activeURL: activeMasterVideoURL,
            isEditorOpen: isEditorOpen,
            canReuseActiveSession: canReuseActiveSession,
            isExporting: isExporting
        )
        switch decision {
        case .focusExisting:
            pendingSwitchMasterVideoURL = nil
        case .confirmSwitchDuringExport:
            pendingSwitchMasterVideoURL = masterVideoURL
        case .loadRecording:
            pendingSwitchMasterVideoURL = nil
            activeMasterVideoURL = masterVideoURL
            openRequestID = UUID()
        }
        return decision
    }

    /// Opens the Recording Editor window for `masterVideoURL` from AppKit or SwiftUI callers.
    func open(masterVideoURL: URL) {
        prepare(masterVideoURL: masterVideoURL)

        if WindowActivation.hasWindow(windowID: RecordingEditorWindow.id) {
            WindowActivation.bringToFront(windowID: RecordingEditorWindow.id)
            return
        }

        if let windowOpener {
            WindowActivation.openAndActivate(windowID: RecordingEditorWindow.id) {
                windowOpener()
            }
            return
        }

        WindowActivation.openAndActivate(windowID: RecordingEditorWindow.id) {
            if let url = URL(string: "macsnap://\(RecordingEditorWindow.id)") {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                NSWorkspace.shared.open(url, configuration: configuration)
            }
        }
    }

    /// Finds the most recently modified recording in the active save folder and stages it for editing.
    @discardableResult
    func prepareLatestRecordingInSaveFolder() -> URL? {
        guard let latest = Self.latestRecordingURL(in: SaveFolder.resolveURL()) else {
            Notifier.post("No recording to edit", body: "Record your screen first to open it in the editor.")
            return nil
        }
        prepare(masterVideoURL: latest)
        return latest
    }

    func openLatestRecordingInSaveFolder() {
        guard let latest = prepareLatestRecordingInSaveFolder() else { return }
        open(masterVideoURL: latest)
    }

    nonisolated static func latestRecordingURL(in folder: URL) -> URL? {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else {
            return nil
        }

        let videos = files.filter { RecordingFileNaming.isRecordingFile($0) }
        guard !videos.isEmpty else { return nil }

        // Prefer raw master recordings (those with an `.events.json` sidecar) over exported clips.
        let withEvents = videos.filter {
            fm.fileExists(atPath: RecordingFileNaming.eventsSidecarURL(for: $0).path(percentEncoded: false))
        }
        let candidates = withEvents.isEmpty ? videos : withEvents

        return candidates.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate > rDate
        }.first
    }
}
