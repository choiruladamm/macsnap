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

    private init() {}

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

        if let existing = NSApp.windows.first(where: { $0.identifier?.rawValue.contains(RecordingEditorWindow.id) == true }) {
            existing.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate()
            return
        }

        if let windowOpener {
            windowOpener()
            NSApplication.shared.activate()
            return
        }

        if let url = URL(string: "macsnap://\(RecordingEditorWindow.id)") {
            NSWorkspace.shared.open(url)
        }
        NSApplication.shared.activate()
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
