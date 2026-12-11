import AppKit
import OSLog
import SwiftUI

/// Presents the post-recording auto-zoom export panel after a recording finishes.
///
/// If a new recording finishes while an earlier export is still running, the running export is
/// detached to finish in the background and post its completion notification instead of being cancelled.
///
/// Closing the card fades it out. Opening the editor from the card opens the editor first and fades
/// the card once the editor window is on screen, so there is never an empty gap between the two.
/// With Reduce Motion the card hides without a fade, still only after the editor is up.
/// The fade runs on the card's content layer, so Core Animation finishes it even while the main
/// thread is busy (the editor loading its recording); a window `alphaValue` fade would freeze.
final class RecordingPostStopController {
    private static let logger = Logger(subsystem: "com.choiruladamm.macsnap", category: "recording")
    static let shared = RecordingPostStopController()

    private var panel: NSPanel?
    private(set) var model: RecordingPostStopModel?
    private var detachedModels: [UUID: RecordingPostStopModel] = [:]
    private var latestLookupTask: Task<Void, Never>?
    /// The card that is fading out (or waiting for the editor window), if any. At most one at a time.
    private var closingPanel: NSPanel?
    private var closingPanelHadShadow = false
    private var closingTask: Task<Void, Never>?
    private let panelBuilder: (RecordingPostStopModel) -> NSPanel?
    private let editorOpener: (URL) -> Void
    private let isEditorOnScreen: () -> Bool
    private let reduceMotion: () -> Bool

    static let fadeOutDuration = 0.18
    /// Longest the card waits for the editor window before it closes anyway.
    static let editorHandoffTimeout: Duration = .milliseconds(800)

    var detachedExportCount: Int {
        detachedModels.count
    }

    init(
        panelBuilder: ((RecordingPostStopModel) -> NSPanel?)? = nil,
        editorOpener: @escaping (URL) -> Void = { RecordingEditorCoordinator.shared.open(masterVideoURL: $0) },
        isEditorOnScreen: @escaping () -> Bool = { WindowActivation.isWindowOnScreen(windowID: RecordingEditorWindow.id) },
        reduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    ) {
        self.panelBuilder = panelBuilder ?? Self.makePanel
        self.editorOpener = editorOpener
        self.isEditorOnScreen = isEditorOnScreen
        self.reduceMotion = reduceMotion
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

        // A new card replaces the old one at the same corner: no fade, so two translucent cards never overlap.
        finishClosingPanel()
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
        let editorOpener = editorOpener
        let onOpenEditor: (URL) -> Void = { [weak self] url in
            guard let self, let weakModel else {
                editorOpener(url)
                return
            }
            self.handOffPanelToEditor(weakModel, url: url)
        }

        let postStopModel: RecordingPostStopModel
        if let exportRunner {
            postStopModel = RecordingPostStopModel(
                masterVideoURL: masterVideoURL,
                eventLog: eventLog,
                defaultConfig: defaultConfig,
                exportRunner: exportRunner,
                notify: notify ?? { title, body in Notifier.post(title, body: body) },
                onOpenEditor: onOpenEditor,
                onDetachToBackground: onDetachToBackground,
                onDismiss: onDismiss
            )
        } else {
            postStopModel = RecordingPostStopModel(
                masterVideoURL: masterVideoURL,
                eventLog: eventLog,
                defaultConfig: defaultConfig,
                notify: notify ?? { title, body in Notifier.post(title, body: body) },
                onOpenEditor: onOpenEditor,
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
        finishClosingPanel()
        panel?.orderOut(nil)
        panel = nil
        model = nil

        let runningDetached = Array(detachedModels.values)
        detachedModels.removeAll()
        for detached in runningDetached {
            detached.cancelExport()
        }
    }

    private func dismissPanelIfActive(_ target: RecordingPostStopModel) {
        guard model === target else { return }
        close(panel, waitingForEditor: false)
        panel = nil
        model = nil
    }

    private func detachPanelToBackgroundIfActive(_ target: RecordingPostStopModel) {
        guard model === target else { return }
        close(panel, waitingForEditor: false)
        panel = nil
        model = nil
        detachOrCleanup(target)
    }

    /// Opens the editor first, then closes the card once the editor window is on screen.
    private func handOffPanelToEditor(_ target: RecordingPostStopModel, url: URL) {
        editorOpener(url)
        guard model === target else { return }
        close(panel, waitingForEditor: true)
        panel = nil
        model = nil
    }

    /// Fades `panel` out and orders it out at the end, or hides it at once with Reduce Motion.
    /// With `waitingForEditor`, the card stays up until the editor window is on screen. The model is
    /// already closing (`RecordingPostStopModel.isClosing`), so clicks and keys on it do nothing.
    private func close(_ panel: NSPanel?, waitingForEditor: Bool) {
        finishClosingPanel()
        guard let panel else { return }
        closingPanel = panel
        closingPanelHadShadow = panel.hasShadow
        guard waitingForEditor else {
            fadeOut(panel)
            return
        }
        let isEditorOnScreen = isEditorOnScreen
        closingTask = Task { [weak self] in
            // ponytail: polls every frame for at most `editorHandoffTimeout`, only during a handoff;
            // switch to a window notification if the editor ever exposes one.
            let deadline = ContinuousClock.now + Self.editorHandoffTimeout
            while !isEditorOnScreen(), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(16))
                if Task.isCancelled { return }
            }
            guard let self, self.closingPanel === panel else { return }
            self.closingTask = nil
            self.fadeOut(panel)
        }
    }

    private func fadeOut(_ panel: NSPanel) {
        guard !reduceMotion(), let content = panel.contentView else {
            finishClosingPanel()
            return
        }
        // A layer-backed view's alpha animates as a Core Animation `opacity` animation in the render
        // server. The window shadow can't follow it, so it goes first instead of lingering after the card.
        content.wantsLayer = true
        panel.hasShadow = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeOutDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            content.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // A newer close or present already finished this panel.
                guard let self, self.closingPanel === panel else { return }
                self.finishClosingPanel()
            }
        }
    }

    /// Orders the closing card out right away and restores it to a fully visible, clickable state.
    private func finishClosingPanel() {
        closingTask?.cancel()
        closingTask = nil
        guard let panel = closingPanel else { return }
        closingPanel = nil
        panel.orderOut(nil)
        panel.contentView?.alphaValue = 1
        panel.hasShadow = closingPanelHadShadow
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

    static func makePanel(for model: RecordingPostStopModel) -> RecordingPostStopPanel {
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
