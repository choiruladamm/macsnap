import AppKit
import SwiftUI

/// Presents the post-recording auto-zoom export panel after a recording finishes.
final class RecordingPostStopController {
    static let shared = RecordingPostStopController()

    private var panel: RecordingPostStopPanel?
    private var model: RecordingPostStopModel?

    private init() {}

    func present(
        masterVideoURL: URL,
        eventLog: RecordingEventLog?,
        autoStartExport: Bool
    ) {
        dismiss()

        let postStopModel = RecordingPostStopModel(
            masterVideoURL: masterVideoURL,
            eventLog: eventLog
        ) { [weak self] in
            self?.dismiss()
        }
        self.model = postStopModel

        let hostingView = NSHostingView(rootView: RecordingPostStopView(model: postStopModel))
        let fittingSize = hostingView.fittingSize
        let width = max(410.0, Double(fittingSize.width))
        let height = max(190.0, Double(fittingSize.height))

        let screen = NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let origin = CGPoint(
            x: Double(visibleFrame.maxX) - width - 20.0,
            y: Double(visibleFrame.minY) + 20.0
        )

        let panel = RecordingPostStopPanel(
            contentRect: CGRect(origin: origin, size: CGSize(width: width, height: height)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = hostingView
        panel.orderFrontRegardless()
        self.panel = panel

        if autoStartExport {
            postStopModel.startExport()
        }
    }

    func presentLatestRecordingInSaveFolder() {
        let folder = SaveFolder.resolveURL()
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else {
            return
        }

        let candidates = files
            .filter { RecordingFileNaming.isRecordingFile($0) }
            .filter {
                let sidecar = RecordingFileNaming.eventsSidecarURL(for: $0)
                return FileManager.default.fileExists(atPath: sidecar.path(percentEncoded: false))
            }
            .sorted { lhs, rhs in
                let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lDate > rDate
            }

        guard let latest = candidates.first else {
            Notifier.post("No recording to export", body: "Record your screen first to export with Auto-Zoom.")
            return
        }

        let sidecar = RecordingFileNaming.eventsSidecarURL(for: latest)
        let log = (try? Data(contentsOf: sidecar)).flatMap { try? RecordingEventLog.decodeJSON($0) }
        present(masterVideoURL: latest, eventLog: log, autoStartExport: false)
    }

    func cancelIfRunning() {
        model?.cancelExport()
        dismiss()
    }

    func dismiss() {
        model?.cancelExport()
        panel?.orderOut(nil)
        panel = nil
        model = nil
    }
}
