import SwiftUI

/// Root view mounted in the `RecordingEditorWindow` scene; loads whichever recording is staged
/// on `RecordingEditorCoordinator` and cleans up player/tasks cleanly on switch or window close.
struct RecordingEditorView: View {
    let coordinator: RecordingEditorCoordinator

    @State private var model: RecordingEditorModel?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.undoManager) private var undoManager

    init(coordinator: RecordingEditorCoordinator = .shared) {
        self.coordinator = coordinator
    }

    private var isModelExporting: Bool {
        model?.exportPhase.isExporting ?? false
    }

    private var canReuseModelSession: Bool {
        guard let model else { return false }
        return model.loadErrorMessage == nil && !model.wasMasterTrashed
    }

    private var isExportSheetPresented: Bool {
        model?.isExportSheetPresented ?? false
    }

    private var shouldShowWindowSwitchAlert: Bool {
        coordinator.pendingSwitchMasterVideoURL != nil && !isExportSheetPresented
    }

    var body: some View {
        Group {
            if let model {
                if let errorMessage = model.loadErrorMessage {
                    ContentUnavailableView(
                        "Couldn’t Open Recording",
                        systemImage: "exclamationmark.triangle",
                        description: Text(errorMessage)
                    )
                } else if model.isLoaded {
                    RecordingEditorWorkspaceView(
                        model: model,
                        pendingSwitchTitle: coordinator.pendingSwitchDisplayTitle,
                        onConfirmPendingSwitch: confirmPendingSwitch,
                        onCancelPendingSwitch: coordinator.cancelPendingSwitch
                    )
                } else {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Loading recording…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ContentUnavailableView(
                    "No Recording Selected",
                    systemImage: "video",
                    description: Text("Choose Edit Recording from Library or click Edit after recording.")
                )
            }
        }
        .frame(
            minWidth: RecordingEditorWindow.minWindowWidth,
            minHeight: RecordingEditorWindow.minWindowHeight
        )
        .onAppear {
            coordinator.setEditorOpen(true)
            coordinator.registerWindowOpener {
                openWindow(id: RecordingEditorWindow.id)
            }
        }
        .task(id: coordinator.openRequestID) {
            await loadActiveRecording()
        }
        .onChange(of: isModelExporting, initial: true) { _, exporting in
            coordinator.setExporting(exporting)
        }
        .onChange(of: canReuseModelSession, initial: true) { _, canReuse in
            coordinator.setCanReuseActiveSession(canReuse)
        }
        .onDisappear {
            tearDownCurrentModel()
            coordinator.setEditorOpen(false)
        }
        .recordingEditorSwitchAlert(
            isActive: shouldShowWindowSwitchAlert,
            nextRecordingTitle: coordinator.pendingSwitchDisplayTitle,
            onConfirmSwitch: confirmPendingSwitch,
            onCancelSwitch: coordinator.cancelPendingSwitch
        )
    }

    private func confirmPendingSwitch() {
        model?.isExportSheetPresented = false
        coordinator.confirmPendingSwitch()
    }

    private func tearDownCurrentModel() {
        guard let existing = model else { return }
        undoManager?.removeAllActions(withTarget: existing)
        existing.tearDown(undoManager: undoManager)
        model = nil
        coordinator.setExporting(false)
        coordinator.setCanReuseActiveSession(false)
    }

    private func loadActiveRecording() async {
        let targetURL = coordinator.activeMasterVideoURL
            ?? RecordingEditorCoordinator.latestRecordingURL(in: SaveFolder.resolveURL())
        guard let targetURL else {
            tearDownCurrentModel()
            return
        }

        // Reuse only a model that finished loading: a URL open can bump `openRequestID` right after the window
        // appears, cancelling the first load mid-way, and an unloaded model would then stay on "Loading…".
        if let existing = model,
           existing.isLoaded,
           existing.loadErrorMessage == nil,
           !existing.wasMasterTrashed,
           RecordingEditorOpenDecision.isSameFile(existing.masterVideoURL, targetURL) {
            return
        }

        tearDownCurrentModel()

        let nextModel = RecordingEditorModel(
            masterVideoURL: targetURL,
            defaultConfig: AppPreferences.recordingExportConfig,
            onRequestClose: {
                tearDownCurrentModel()
                dismissWindow(id: RecordingEditorWindow.id)
            }
        ) { result, format in
            NotificationCenter.default.post(
                name: RecordingCoordinator.didFinishRecordingNotification,
                object: result.outputURL
            )
            if AppPreferences.showCaptureNotification {
                Notifier.post(
                    format == .mp4 ? "Recording exported" : "GIF exported",
                    body: result.outputURL.lastPathComponent
                )
            }
        }
        nextModel.syncUndoState(from: undoManager)
        self.model = nextModel
        await nextModel.load()
        nextModel.syncUndoState(from: undoManager)
    }
}
