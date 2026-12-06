import AppKit
import Foundation
import Observation

/// Coordinates opening the Recording Editor window from post-stop, Library, or `macsnap://edit-last-recording`.
@Observable
final class RecordingEditorCoordinator {
    static let shared = RecordingEditorCoordinator()

    private(set) var activeMasterVideoURL: URL?
    private(set) var openRequestID = UUID()

    @ObservationIgnored private var windowOpener: (() -> Void)?
    @ObservationIgnored private var libraryObserverTokens: [any NSObjectProtocol] = []

    private init() {
        startObservingLibraryChanges()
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
                guard let self, let oldURL, let newURL,
                      self.activeMasterVideoURL?.standardizedFileURL == oldURL.standardizedFileURL else {
                    return
                }
                self.activeMasterVideoURL = newURL
            }
        }
        let trashToken = center.addObserver(
            forName: LibraryFileOperations.didTrashCapturesNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let trashedURLs = notification.userInfo?[LibraryFileOperations.trashedURLsUserInfoKey] as? [URL]
            MainActor.assumeIsolated {
                guard let self, let trashedURLs,
                      let active = self.activeMasterVideoURL?.standardizedFileURL else {
                    return
                }
                if trashedURLs.contains(where: { $0.standardizedFileURL == active }) {
                    self.activeMasterVideoURL = nil
                }
            }
        }
        libraryObserverTokens = [renameToken, trashToken]
    }

    func registerWindowOpener(_ opener: @escaping () -> Void) {
        windowOpener = opener
    }

    /// Stages `masterVideoURL` as the editor's active target before opening the SwiftUI window scene.
    func prepare(masterVideoURL: URL) {
        activeMasterVideoURL = masterVideoURL
        openRequestID = UUID()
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
