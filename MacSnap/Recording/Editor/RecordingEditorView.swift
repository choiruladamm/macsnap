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
                    RecordingEditorWorkspaceView(model: model)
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
            coordinator.registerWindowOpener {
                openWindow(id: RecordingEditorWindow.id)
            }
        }
        .task(id: coordinator.openRequestID) {
            await loadActiveRecording()
        }
        .onDisappear {
            tearDownCurrentModel()
        }
    }

    private func tearDownCurrentModel() {
        guard let existing = model else { return }
        undoManager?.removeAllActions(withTarget: existing)
        existing.tearDown(undoManager: undoManager)
        model = nil
    }

    private func loadActiveRecording() async {
        tearDownCurrentModel()

        let targetURL = coordinator.activeMasterVideoURL
            ?? RecordingEditorCoordinator.latestRecordingURL(in: SaveFolder.resolveURL())
        guard let targetURL else { return }

        let nextModel = RecordingEditorModel(
            masterVideoURL: targetURL,
            defaultConfig: AppPreferences.recordingExportConfig,
            onRequestClose: {
                tearDownCurrentModel()
                dismissWindow(id: RecordingEditorWindow.id)
            }
        ) { result, format in
            if format == .mp4 {
                NotificationCenter.default.post(
                    name: RecordingCoordinator.didFinishRecordingNotification,
                    object: result.outputURL
                )
            }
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
