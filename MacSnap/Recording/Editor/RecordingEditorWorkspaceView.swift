import CoreGraphics
import SwiftUI

/// Main Recording Editor workspace combining live preview, transport controls, multi-track timeline,
/// toggleable style/segment inspector, keyboard shortcuts (Space, J/K/L, arrows, Delete, ⌘Z/⇧⌘Z), and export sheet.
struct RecordingEditorWorkspaceView: View {
    @Bindable var model: RecordingEditorModel
    let previewSnapshotImage: CGImage?

    @State private var isInspectorVisible = true
    @FocusState private var isWorkspaceFocused: Bool
    @Environment(\.undoManager) private var undoManager

    init(model: RecordingEditorModel, previewSnapshotImage: CGImage? = nil) {
        self.model = model
        self.previewSnapshotImage = previewSnapshotImage
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 12) {
                warningBanners

                RecordingPreviewStageView(model: model, snapshotImage: previewSnapshotImage)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                RecordingTransportBarView(model: model)

                RecordingTimelineView(model: model)
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .padding(14)

            if isInspectorVisible {
                Divider()
                RecordingEditorInspectorView(model: model)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .focusable()
        .focused($isWorkspaceFocused)
        .focusEffectDisabled()
        .onAppear {
            isWorkspaceFocused = true
            model.observeUndoManager(undoManager)
        }
        .onChange(of: undoManager) { _, nextUndoManager in
            model.observeUndoManager(nextUndoManager)
        }
        .onKeyPress(.space, phases: .down) { _ in
            model.togglePlayPause()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "jJkKlL"), phases: .down) { press in
            handleShuttleKey(press)
        }
        .onKeyPress(.leftArrow, phases: [.down, .repeat]) { press in
            let step = press.modifiers.contains(.shift) ? -1.0 : -0.1
            model.step(bySeconds: step)
            return .handled
        }
        .onKeyPress(.rightArrow, phases: [.down, .repeat]) { press in
            let step = press.modifiers.contains(.shift) ? 1.0 : 0.1
            model.step(bySeconds: step)
            return .handled
        }
        .onKeyPress(.delete, phases: .down) { _ in
            guard model.selectedSegmentID != nil else { return .ignored }
            model.deleteSelectedSegment(undoManager: undoManager)
            return .handled
        }
        .onKeyPress(.deleteForward, phases: .down) { _ in
            guard model.selectedSegmentID != nil else { return .ignored }
            model.deleteSelectedSegment(undoManager: undoManager)
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "zZ"), phases: .down) { press in
            handleUndoRedoKey(press)
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button("Undo", systemImage: "arrow.uturn.backward") {
                    model.performUndo(using: undoManager)
                }
                .disabled(!model.canUndo)
                .help("Undo (⌘Z)")

                Button("Redo", systemImage: "arrow.uturn.forward") {
                    model.performRedo(using: undoManager)
                }
                .disabled(!model.canRedo)
                .help("Redo (⇧⌘Z)")
            }

            ToolbarItemGroup(placement: .primaryAction) {
                Button(
                    isInspectorVisible ? "Hide Inspector" : "Show Inspector",
                    systemImage: "sidebar.trailing"
                ) {
                    isInspectorVisible.toggle()
                }
                .help("Toggle Inspector")

                Button {
                    model.resetExportPhase()
                    model.isExportSheetPresented = true
                } label: {
                    Label("Export…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.isLoaded)
                .help("Export MP4 or GIF")
            }
        }
        .navigationTitle(model.recordingTitle)
        .navigationSubtitle(subtitleText)
        .sheet(isPresented: $model.isExportSheetPresented) {
            RecordingExportSheetView(model: model)
        }
        .alert("Couldn’t Save Project", isPresented: $model.isSaveErrorPresented) {
            Button("OK", role: .cancel) {
                model.dismissSaveError()
            }
        } message: {
            Text(model.saveErrorMessage ?? "")
        }
    }

    @ViewBuilder
    private var warningBanners: some View {
        if let projectError = model.projectFileErrorMessage {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Saved edits couldn’t be loaded. New edits won’t be saved until you choose Start Fresh.")
                        .font(.callout.weight(.medium))
                    Text(projectError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 8)

                Button("Start Fresh") {
                    model.startFreshProject()
                }
                .controlSize(.small)
                .help("Back up the unreadable project file to .bak and resume saving")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.orange.opacity(0.12), in: .rect(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(.orange.opacity(0.35), lineWidth: 1)
            }
        }

        if let eventLogError = model.eventLogErrorMessage {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Cursor and zoom data couldn’t be read.")
                        .font(.callout.weight(.medium))
                    Text("\(eventLogError) Preview won’t show cursor redraw or auto-zoom.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.orange.opacity(0.12), in: .rect(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(.orange.opacity(0.35), lineWidth: 1)
            }
        }
    }

    private var subtitleText: String {
        let duration = RecordingTransportBarView.formatTimecode(model.trimmedDuration)
        return model.isTrimmed ? "\(duration) · Trimmed" : duration
    }

    private func handleShuttleKey(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.subtracting(.capsLock).isEmpty else { return .ignored }
        switch press.characters.lowercased() {
        case "j":
            model.shuttleBackward()
            return .handled
        case "k":
            model.pause()
            return .handled
        case "l":
            model.shuttleForward()
            return .handled
        default:
            return .ignored
        }
    }

    private func handleUndoRedoKey(_ press: KeyPress) -> KeyPress.Result {
        let modifiers = press.modifiers.subtracting(.capsLock)
        if modifiers == .command {
            model.performUndo(using: undoManager)
            return .handled
        }
        if modifiers == [.command, .shift] {
            model.performRedo(using: undoManager)
            return .handled
        }
        return .ignored
    }
}
