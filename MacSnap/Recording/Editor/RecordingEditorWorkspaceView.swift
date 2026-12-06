import CoreGraphics
import SwiftUI

/// Main Recording Editor workspace combining live preview, transport controls, multi-track timeline,
/// contextual inspector, keyboard shortcuts (see `RecordingEditorShortcutsView`), and export sheet.
struct RecordingEditorWorkspaceView: View {
    @Bindable var model: RecordingEditorModel
    let previewSnapshotImage: CGImage?
    let pendingSwitchTitle: String?
    let onConfirmPendingSwitch: () -> Void
    let onCancelPendingSwitch: () -> Void

    @State private var isInspectorVisible = true
    @State private var isShortcutsPresented = false
    @FocusState private var isWorkspaceFocused: Bool
    @Environment(\.undoManager) private var undoManager

    init(
        model: RecordingEditorModel,
        previewSnapshotImage: CGImage? = nil,
        isInspectorVisible: Bool = true,
        pendingSwitchTitle: String? = nil,
        onConfirmPendingSwitch: @escaping () -> Void = {},
        onCancelPendingSwitch: @escaping () -> Void = {}
    ) {
        self.model = model
        self.previewSnapshotImage = previewSnapshotImage
        self.pendingSwitchTitle = pendingSwitchTitle
        self.onConfirmPendingSwitch = onConfirmPendingSwitch
        self.onCancelPendingSwitch = onCancelPendingSwitch
        _isInspectorVisible = State(initialValue: isInspectorVisible)
    }

    var body: some View {
        #if MACSNAP_RENDER_METRICS
        let _ = RecordingEditorRenderMetrics.workspaceBody += 1
        #endif
        workspaceWithKeyboardHandlers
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
                    Button("Keyboard Shortcuts", systemImage: "keyboard") {
                        isShortcutsPresented.toggle()
                    }
                    .help("Keyboard Shortcuts")
                    .popover(isPresented: $isShortcutsPresented, arrowEdge: .bottom) {
                        RecordingEditorShortcutsView()
                    }

                    Button {
                        model.resetExportPhase()
                        model.isExportSheetPresented = true
                    } label: {
                        Label("Export…", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.isLoaded)
                    .help("Export MP4 or GIF (⌘E)")
                    .keyboardShortcut("e", modifiers: .command)

                    Button(
                        isInspectorVisible ? "Hide Inspector" : "Show Inspector",
                        systemImage: "sidebar.trailing"
                    ) {
                        withAnimation(.snappy(duration: 0.2)) {
                            isInspectorVisible.toggle()
                        }
                    }
                    .help(isInspectorVisible ? "Hide Inspector (⌥⌘I)" : "Show Inspector (⌥⌘I)")
                    .keyboardShortcut("i", modifiers: [.command, .option])
                }
            }
            .navigationTitle(model.recordingTitle)
            .navigationSubtitle(subtitleText)
            .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
            .sheet(isPresented: $model.isExportSheetPresented) {
                RecordingExportSheetView(
                    model: model,
                    pendingSwitchTitle: pendingSwitchTitle,
                    onConfirmPendingSwitch: onConfirmPendingSwitch,
                    onCancelPendingSwitch: onCancelPendingSwitch
                )
            }
            .alert("Couldn’t Save Project", isPresented: $model.isSaveErrorPresented) {
                Button("OK", role: .cancel) {
                    model.dismissSaveError()
                }
            } message: {
                Text(model.saveErrorMessage ?? "")
            }
    }

    private var workspaceLayout: some View {
        HStack(spacing: 0) {
            VStack(spacing: 12) {
                warningBanners

                RecordingPreviewStageView(
                    model: model,
                    snapshotImage: previewSnapshotImage,
                    onFocusWorkspace: focusWorkspace
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                RecordingTransportBarView(model: model, onFocusWorkspace: focusWorkspace)

                RecordingTimelineView(model: model, onFocusWorkspace: focusWorkspace)
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .padding(14)

            if isInspectorVisible {
                Divider()
                RecordingEditorInspectorView(model: model, onFocusWorkspace: focusWorkspace)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .background {
            deleteShortcutButtons
        }
    }

    private var deleteShortcutButtons: some View {
        // Window-scoped shortcuts catch unmodified Delete / Forward Delete even when an
        // AppKit control inside the inspector Form or transport bar holds first responder.
        ZStack {
            Button("Delete Zoom Segment", action: deleteSelectedSegmentIfPossible)
                .keyboardShortcut(.delete, modifiers: [])
                .disabled(!canDeleteSelectedSegment)

            Button("Forward Delete Zoom Segment", action: deleteSelectedSegmentIfPossible)
                .keyboardShortcut(.deleteForward, modifiers: [])
                .disabled(!canDeleteSelectedSegment)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var workspaceWithKeyboardHandlers: some View {
        workspaceLayout
            .focusable()
            .focused($isWorkspaceFocused)
            .focusEffectDisabled()
            .focusedSceneValue(
                \.recordingEditorDeleteContext,
                canDeleteSelectedSegment
                    ? RecordingEditorDeleteContext(model: model, undoManager: undoManager)
                    : nil
            )
            .onDeleteCommand(perform: deleteSelectedSegmentIfPossible)
            .onAppear {
                focusWorkspace()
                Task { focusWorkspace() }
                model.observeUndoManager(undoManager)
            }
            .onChange(of: model.selectedSegmentID) { _, nextSegmentID in
                if nextSegmentID != nil {
                    focusWorkspace()
                }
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
                if press.modifiers.contains(.shift) {
                    model.step(bySeconds: -1.0)
                } else {
                    model.step(byFrames: -1)
                }
                return .handled
            }
            .onKeyPress(.rightArrow, phases: [.down, .repeat]) { press in
                if press.modifiers.contains(.shift) {
                    model.step(bySeconds: 1.0)
                } else {
                    model.step(byFrames: 1)
                }
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "iIoO"), phases: .down) { press in
                handleTrimKey(press)
            }
            .onKeyPress(.escape, phases: .down) { _ in
                guard model.selectedSegmentID != nil || model.isTrimSelected else { return .ignored }
                model.clearSelection()
                return .handled
            }
            .onKeyPress(.delete, phases: .down) { _ in
                guard canDeleteSelectedSegment else { return .ignored }
                deleteSelectedSegmentIfPossible()
                return .handled
            }
            .onKeyPress(.deleteForward, phases: .down) { _ in
                guard canDeleteSelectedSegment else { return .ignored }
                deleteSelectedSegmentIfPossible()
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "zZ"), phases: .down) { press in
                handleZKey(press)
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

    private var canDeleteSelectedSegment: Bool {
        model.selectedSegmentID != nil
            && !model.isExportSheetPresented
            && !model.isSaveErrorPresented
    }

    private func focusWorkspace() {
        if !isWorkspaceFocused {
            isWorkspaceFocused = true
        }
    }

    private func deleteSelectedSegmentIfPossible() {
        guard canDeleteSelectedSegment else { return }
        model.deleteSelectedSegment(undoManager: undoManager)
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

    private func handleTrimKey(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.subtracting(.capsLock).isEmpty else { return .ignored }
        switch press.characters.lowercased() {
        case "i":
            model.setTrimInAtPlayhead(undoManager: undoManager)
            return .handled
        case "o":
            model.setTrimOutAtPlayhead(undoManager: undoManager)
            return .handled
        default:
            return .ignored
        }
    }

    /// Z adds a zoom at the playhead; ⌘Z / ⇧⌘Z undo and redo.
    private func handleZKey(_ press: KeyPress) -> KeyPress.Result {
        let modifiers = press.modifiers.subtracting(.capsLock)
        if modifiers.isEmpty {
            model.addSegmentAtPlayhead(undoManager: undoManager)
            return .handled
        }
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
