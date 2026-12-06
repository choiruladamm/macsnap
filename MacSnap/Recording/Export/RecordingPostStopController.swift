import AppKit
import OSLog
import SwiftUI

/// Presents the post-recording auto-zoom export panel after a recording finishes.
///
/// If a new recording finishes while an earlier export is still running, the running export is
/// detached to finish in the background and post its completion notification instead of being cancelled.
final class RecordingPostStopController {
    private static let logger = Logger(subsystem: "com.choiruladamm.macsnap", category: "recording")
    static let shared = RecordingPostStopController()

    private var panel: RecordingPostStopPanel?
    private(set) var model: RecordingPostStopModel?
    private var detachedModels: [UUID: RecordingPostStopModel] = [:]
    private var latestLookupTask: Task<Void, Never>?
    private let panelBuilder: (RecordingPostStopModel) -> RecordingPostStopPanel?

    var detachedExportCount: Int {
        detachedModels.count
    }

    init(panelBuilder: ((RecordingPostStopModel) -> RecordingPostStopPanel?)? = nil) {
        self.panelBuilder = panelBuilder ?? Self.makePanel
    }

    func present(
        masterVideoURL: URL,
        eventLog: RecordingEventLog?,
        autoStartExport: Bool,
        defaultConfig: RecordingExportConfig? = nil,
        exportRunner: RecordingPostStopModel.ExportRunner? = nil,
        notify: ((String, String) -> Void)? = nil
    ) {
        if let current = model, current.masterVideoURL == masterVideoURL, current.phase.isExporting {
            panel?.orderFrontRegardless()
            panel?.makeKey()
            return
        }

        // Detach any running export so opening a new post-stop panel never kills an in-flight export.
        panel?.orderOut(nil)
        panel = nil
        if let existingModel = model {
            model = nil
            detachOrCleanup(existingModel)
        }

        weak var weakModel: RecordingPostStopModel?
        let onDismiss: () -> Void = { [weak self] in
            guard let self, let weakModel else { return }
            self.dismissPanelIfActive(weakModel)
        }
        let onDetachToBackground: () -> Void = { [weak self] in
            guard let self, let weakModel else { return }
            self.detachPanelToBackgroundIfActive(weakModel)
        }

        let postStopModel: RecordingPostStopModel
        if let exportRunner {
            postStopModel = RecordingPostStopModel(
                masterVideoURL: masterVideoURL,
                eventLog: eventLog,
                defaultConfig: defaultConfig,
                exportRunner: exportRunner,
                notify: notify ?? { title, body in Notifier.post(title, body: body) },
                onDetachToBackground: onDetachToBackground,
                onDismiss: onDismiss
            )
        } else {
            postStopModel = RecordingPostStopModel(
                masterVideoURL: masterVideoURL,
                eventLog: eventLog,
                defaultConfig: defaultConfig,
                notify: notify ?? { title, body in Notifier.post(title, body: body) },
                onDetachToBackground: onDetachToBackground,
                onDismiss: onDismiss
            )
        }
        weakModel = postStopModel
        self.model = postStopModel

        if let panel = panelBuilder(postStopModel) {
            panel.orderFrontRegardless()
            panel.makeKey()
            self.panel = panel
        }

        postStopModel.prepareMetadata()

        if autoStartExport {
            postStopModel.startExport()
        }
    }

    /// Finds the newest recording with an `.events.json` sidecar and opens the post-stop panel for it.
    /// With `autoStartExport`, it also exports right away with the current export settings,
    /// exactly like pressing Export (`macsnap://export-last-recording`); otherwise it only shows
    /// the panel (`macsnap://show-last-recording`).
    func presentLatestRecordingInSaveFolder(autoStartExport: Bool = false) {
        latestLookupTask?.cancel()
        let folder = SaveFolder.resolveURL()
        latestLookupTask = Task { @concurrent [weak self] in
            let latest = Self.findLatestRecordingWithSidecar(in: folder)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.latestLookupTask = nil
                guard let latest else {
                    if autoStartExport {
                        Self.logger.info("export-last-recording found no recording with an events sidecar")
                    } else {
                        Notifier.post("No recording to export", body: "Record your screen first to export with Auto-Zoom.")
                    }
                    return
                }
                self.present(masterVideoURL: latest, eventLog: nil, autoStartExport: autoStartExport)
            }
        }
    }

    /// Cancels both the active panel export and all detached background exports (used on app termination).
    func cancelIfRunning() {
        latestLookupTask?.cancel()
        latestLookupTask = nil

        model?.cancelExport()
        model?.cancelNonExportTasks()
        panel?.orderOut(nil)
        panel = nil
        model = nil

        let runningDetached = Array(detachedModels.values)
        detachedModels.removeAll()
        for detached in runningDetached {
            detached.cancelExport()
        }
    }

    func dismiss() {
        model?.cancelExport()
        model?.cancelNonExportTasks()
        panel?.orderOut(nil)
        panel = nil
        model = nil
    }

    private func dismissPanelIfActive(_ target: RecordingPostStopModel) {
        guard model === target else { return }
        panel?.orderOut(nil)
        panel = nil
        model = nil
    }

    private func detachPanelToBackgroundIfActive(_ target: RecordingPostStopModel) {
        guard model === target else { return }
        panel?.orderOut(nil)
        panel = nil
        model = nil
        detachOrCleanup(target)
    }

    private func detachOrCleanup(_ target: RecordingPostStopModel) {
        if target.phase.isExporting {
            let modelID = target.id
            detachedModels[modelID] = target
            target.detachForBackgroundCompletion { [weak self] in
                self?.detachedModels.removeValue(forKey: modelID)
            }
        } else {
            target.cancelNonExportTasks()
        }
    }

    private static func makePanel(for model: RecordingPostStopModel) -> RecordingPostStopPanel {
        let hostingView = NSHostingView(rootView: RecordingPostStopView(model: model))
        // The card's size follows its phase; the panel keeps its bottom-right corner (see `RecordingPostStopPanel`).
        hostingView.sizingOptions = [.minSize, .maxSize]
        let fittingSize = hostingView.fittingSize
        let width = Double(fittingSize.width)
        let height = Double(fittingSize.height)

        // Bottom-right of the display that was recorded.
        let recordedScreen = model.sourceDisplayID.flatMap { displayID in
            NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
            }
        }
        let screen = recordedScreen ?? NSScreen.main ?? NSScreen.screens.first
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
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // Dragging the preview drags the file out, so the card itself stays put.
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.bottomRightAnchor = CGPoint(x: Double(visibleFrame.maxX) - 20.0, y: Double(visibleFrame.minY) + 20.0)
        panel.anchorBounds = visibleFrame.insetBy(dx: 12, dy: 12)
        panel.shouldInterceptEscape = { [weak model] in
            guard let model else { return false }
            return model.isShowingExportOptions || model.pendingAction != nil
        }
        panel.onEscape = { [weak model] in
            model?.handleEscape()
        }
        panel.contentView = hostingView
        panel.setFrame(panel.frame, display: false)
        return panel
    }

    private nonisolated static func findLatestRecordingWithSidecar(in folder: URL) -> URL? {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else {
            return nil
        }

        return files
            .filter { RecordingFileNaming.isRecordingFile($0) }
            .filter {
                let sidecar = RecordingFileNaming.eventsSidecarURL(for: $0)
                return fm.fileExists(atPath: sidecar.path(percentEncoded: false))
            }
            .sorted { lhs, rhs in
                let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lDate > rDate
            }
            .first
    }
}
