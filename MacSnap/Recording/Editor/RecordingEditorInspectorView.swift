import SwiftUI

/// Contextual inspector: recording-level settings when nothing is selected, the selected zoom
/// segment's controls when a block is selected, and trim fields when a trim handle is selected.
struct RecordingEditorInspectorView: View {
    let model: RecordingEditorModel
    let onFocusWorkspace: () -> Void
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: RecordingEditorModel, onFocusWorkspace: @escaping () -> Void = {}) {
        self.model = model
        self.onFocusWorkspace = onFocusWorkspace
    }

    @State private var zoomLevelDraft = RecordingTimelineEditor.defaultNewSegmentZoomLevel
    @State private var paddingDraft = 0.06
    @State private var cornerRadiusDraft = 18.0
    @State private var shadowRadiusDraft = 24.0
    @State private var isDraggingZoom = false
    @State private var isDraggingPadding = false
    @State private var isDraggingCornerRadius = false
    @State private var isDraggingShadow = false

    static let width = 280.0
    private let backgroundColumns = Array(
        repeating: GridItem(.flexible(minimum: 20), spacing: 6),
        count: RecordingFrameBackgroundPreset.allCases.count
    )

    var body: some View {
        #if MACSNAP_RENDER_METRICS
        let _ = RecordingEditorRenderMetrics.inspectorBody += 1
        #endif
        // Keyed on recording vs. selection, not the segment id or selection kind, so switching
        // between two segments, or between a segment and trim, updates in place instead of sliding.
        ZStack {
            VStack(spacing: 0) {
                if let title = context.title {
                    contextHeader(title: title)
                    Divider()
                }
                inspectorForm
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .id(context == .recording)
            .transition(transition(for: context))
        }
        .clipped()
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .easeInOut(duration: 0.2), value: context == .recording)
        .frame(width: Self.width)
        .background(.background.secondary, ignoresSafeAreaEdges: [])
        .onAppear(perform: syncDraftsFromModel)
        .onChange(of: model.project) { syncDraftsFromModel() }
        .onChange(of: model.selectedSegmentID) { syncDraftsFromModel() }
    }

    private enum Context: Hashable {
        case recording, segment, trim

        var title: String? {
            switch self {
            case .recording: nil
            case .segment: "Zoom Segment"
            case .trim: "Trim"
            }
        }
    }

    private var context: Context {
        if model.selectedSegment != nil { .segment } else if model.isTrimSelected { .trim } else { .recording }
    }

    /// Push-style: recording settings live on the leading side, selection contexts on the trailing
    /// side, so drilling in slides from trailing and going back slides from leading.
    private func transition(for context: Context) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .move(edge: context == .recording ? .leading : .trailing).combined(with: .opacity)
    }

    private func contextHeader(title: String) -> some View {
        HStack(spacing: 4) {
            Button(action: backToRecording) {
                Label("Recording", systemImage: "chevron.left")
            }
            .help("Back to recording settings (Esc)")
            .accessibilityLabel("Back to recording settings")

            Spacer()

            Button("Done", action: backToRecording)
                .help("Done editing \(title.lowercased()), back to recording settings (Esc)")
                .accessibilityLabel("Done editing \(title.lowercased())")
        }
        // Accent, not the default secondary label colour, which read as disabled on device.
        .foregroundStyle(.tint)
        // Overlay, not between spacers, so the title stays centred although the back button is
        // wider than Done.
        .overlay {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .frame(height: 34)
    }

    private func backToRecording() {
        model.clearSelection()
        onFocusWorkspace()
    }

    @ViewBuilder
    private var inspectorForm: some View {
        let form = Form {
            if let segment = model.selectedSegment {
                segmentSections(segment)
            } else if model.isTrimSelected {
                trimSections
            } else {
                recordingSections
            }
        }
        .formStyle(.grouped)
        .controlSize(.small)
        .scrollContentBackground(.hidden)
        .clipped()

        if #available(macOS 26.0, *) {
            form.scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            form
        }
    }

    // MARK: - Recording Level (nothing selected)

    @ViewBuilder
    private var recordingSections: some View {
        Section {
            Toggle("Auto-zoom", isOn: binding(\.autoZoomEnabled) { model.setAutoZoomEnabled($0, undoManager: undoManager) })
                .toggleStyle(.switch)

            Picker("Style", selection: Binding(
                get: { model.zoomStyle },
                set: { model.setZoomStyle($0, undoManager: undoManager) }
            )) {
                ForEach(ZoomStyle.allCases) { style in
                    Text(style.title).tag(style)
                }
            }
            .pickerStyle(.segmented)
            .disabled(model.eventLog == nil)

            if model.zoomStyle == .clicks {
                Picker("Sensitivity", selection: Binding(
                    get: { model.zoomSensitivity },
                    set: { model.setZoomSensitivity($0, undoManager: undoManager) }
                )) {
                    ForEach(ZoomSensitivity.allCases) { sensitivity in
                        Text(sensitivity.title).tag(sensitivity)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(model.eventLog == nil)
            }

            if model.project.segments.isEmpty {
                zoomEmptyState
            } else {
                LabeledContent("Segments") {
                    Text(model.project.segments.count, format: .number)
                        .monospacedDigit()
                }
            }
        } header: {
            Text("Zoom")
        } footer: {
            Text(model.eventLog == nil
                 ? "No cursor data was recorded, so automatic zooms aren’t available. Add zooms manually."
                 : "\(model.zoomStyle.subtitle) Changing style updates automatic zooms while keeping any you added or edited.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        Section("Cursor") {
            // A menu, not a segmented control: the three segments are wider than an inspector row,
            // and whenever a switch in this section changed, AppKit briefly laid the control out at
            // that natural width before SwiftUI squeezed it back, so it visibly jumped.
            Picker("Size", selection: binding(\.cursorStyle.size) { model.setCursorSize($0, undoManager: undoManager) }) {
                ForEach(RecordingCursorSize.allCases) { size in
                    Text(size.title).tag(size)
                }
            }
            .pickerStyle(.menu)

            Toggle("Click highlight", isOn: binding(\.cursorStyle.showClickHighlight) {
                model.setClickHighlight($0, undoManager: undoManager)
            })
            .toggleStyle(.switch)

            Toggle("Hide when idle", isOn: binding(\.cursorStyle.hideWhenIdle) {
                model.setHideIdleCursor($0, undoManager: undoManager)
            })
            .toggleStyle(.switch)
        }

        Section {
            if model.hasRecordedShortcuts {
                Toggle("Show pressed shortcuts", isOn: binding(\.showKeyboardShortcuts) {
                    model.setShowKeyboardShortcuts($0, undoManager: undoManager)
                })
                .toggleStyle(.switch)
                .accessibilityLabel("Show key overlay in preview and export")
                .accessibilityHint("Shows or hides recorded shortcuts near the bottom of the video.")

                LabeledContent("Recorded") {
                    Text(model.recordedShortcutCount, format: .number)
                        .monospacedDigit()
                }
            } else {
                Toggle("Show pressed shortcuts", isOn: .constant(false))
                    .toggleStyle(.switch)
                    .foregroundStyle(.secondary)
                    .disabled(true)
                    .accessibilityLabel("Show key overlay in preview and export")
                    .accessibilityHint("Unavailable because no keyboard shortcuts were recorded in this clip.")
            }
        } header: {
            Text("Key Overlay")
        } footer: {
            Text(model.hasRecordedShortcuts
                 ? "Shown near the bottom center of the video, unaffected by zoom."
                 : "No shortcuts were recorded in this clip. Turn on “Show keyboard shortcuts in recordings” in Settings → Recording.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        frameSection

        if model.isTrimmed {
            Section("Trim") {
                trimSummaryRows
                Button("Reset Trim", systemImage: "arrow.counterclockwise") {
                    model.resetTrim(undoManager: undoManager)
                }
            }
        }
    }

    private var zoomEmptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "plus.magnifyingglass")
                .font(.title2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("No zoom segments yet")
                .font(.callout.weight(.medium))
            Text(
                model.eventLog == nil
                    ? "Press Add Zoom to zoom in at the playhead."
                    : "Press Add Zoom or \(RecordingEditorModel.autoDetectTitle)."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            HStack(spacing: 8) {
                Button("Add Zoom") {
                    model.addSegmentAtPlayhead(undoManager: undoManager)
                    onFocusWorkspace()
                }
                .disabled(!model.canAddZoomSegment)
                .help(model.addZoomHelpText)
                if model.eventLog != nil {
                    Button(RecordingEditorModel.autoDetectTitle) {
                        model.autoDetectSegments(undoManager: undoManager)
                        onFocusWorkspace()
                    }
                    .help(RecordingEditorModel.autoDetectHelpText)
                }
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var frameSection: some View {
        Section("Frame") {
            Toggle("Background & shadow", isOn: binding(\.frameStyle.isEnabled) {
                model.setFrameStyleEnabled($0, undoManager: undoManager)
            })
            .toggleStyle(.switch)

            if model.project.frameStyle.isEnabled {
                LazyVGrid(columns: backgroundColumns, spacing: 8) {
                    ForEach(RecordingFrameBackgroundPreset.allCases) { preset in
                        backgroundSwatch(preset)
                    }
                }
                .padding(.vertical, 2)

                sliderRow(
                    title: "Padding",
                    valueText: paddingDraft.formatted(.percent.precision(.fractionLength(0))),
                    value: $paddingDraft,
                    modelValue: model.project.frameStyle.paddingFraction,
                    isDragging: $isDraggingPadding,
                    range: 0.0...0.20,
                    step: 0.01,
                    actionName: "Adjust Padding",
                    onPreviewChange: { model.previewFramePadding($0) },
                    onDiscreteChange: { model.setFramePadding($0, undoManager: undoManager) }
                )

                sliderRow(
                    title: "Corners",
                    valueText: "\(Int(cornerRadiusDraft.rounded())) pt",
                    value: $cornerRadiusDraft,
                    modelValue: model.project.frameStyle.cornerRadius,
                    isDragging: $isDraggingCornerRadius,
                    range: 0.0...36.0,
                    step: 1.0,
                    actionName: "Adjust Corner Radius",
                    onPreviewChange: { model.previewFrameCornerRadius($0) },
                    onDiscreteChange: { model.setFrameCornerRadius($0, undoManager: undoManager) }
                )

                sliderRow(
                    title: "Shadow",
                    valueText: "\(Int(shadowRadiusDraft.rounded())) pt",
                    value: $shadowRadiusDraft,
                    modelValue: model.project.frameStyle.shadowRadius,
                    isDragging: $isDraggingShadow,
                    range: 0.0...40.0,
                    step: 1.0,
                    actionName: "Adjust Shadow",
                    onPreviewChange: { model.previewFrameShadowRadius($0) },
                    onDiscreteChange: { model.setFrameShadowRadius($0, undoManager: undoManager) }
                )
            }
        }
    }

    // MARK: - Zoom Segment

    @ViewBuilder
    private func segmentSections(_ segment: ZoomSegment) -> some View {
        Section {
            LabeledContent("Source") {
                Label(segment.sourceTitle, systemImage: segment.sourceSymbol)
            }

            sliderRow(
                title: "Zoom level",
                valueText: "\(zoomLevelDraft.formatted(.number.precision(.fractionLength(1))))×",
                value: $zoomLevelDraft,
                modelValue: segment.zoomLevel,
                isDragging: $isDraggingZoom,
                range: RecordingTimelineEditor.minZoomLevel...RecordingTimelineEditor.maxZoomLevel,
                step: 0.1,
                actionName: "Change Zoom Level",
                onPreviewChange: {
                    model.setSegmentZoomLevel($0, for: segment.id, undoManager: undoManager, isInteractive: true)
                },
                onDiscreteChange: {
                    model.setSegmentZoomLevel($0, for: segment.id, undoManager: undoManager)
                }
            )

            LabeledContent("Range") {
                Text("\(timecode(segment.startTime)) – \(timecode(segment.endTime))")
                    .monospacedDigit()
            }
            LabeledContent("Length") {
                Text(timecode(segment.endTime - segment.startTime))
                    .monospacedDigit()
            }
        } header: {
            Text("Zoom")
        }

        Section {
            LabeledContent("Center") {
                Text("X \(segment.focus.x.formatted(.percent.precision(.fractionLength(0)))) · Y \(segment.focus.y.formatted(.percent.precision(.fractionLength(0))))")
                    .monospacedDigit()
            }
            Button("Center Focus", systemImage: "scope") {
                model.setSegmentFocus(.center, for: segment.id, undoManager: undoManager)
                onFocusWorkspace()
            }
        } header: {
            Text("Focus")
        } footer: {
            Text("Click the preview to move the focus point.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Section {
            Button("Delete Segment", systemImage: "trash", role: .destructive) {
                model.deleteSegment(id: segment.id, undoManager: undoManager)
                onFocusWorkspace()
            }
            .help("Delete the selected zoom segment (Delete)")
        }
    }

    // MARK: - Trim (trim handle selected)

    @ViewBuilder
    private var trimSections: some View {
        Section("Range") {
            trimSummaryRows
        }
        Section {
            Button("Set In to Playhead", systemImage: "arrow.right.to.line") {
                model.setTrimInAtPlayhead(undoManager: undoManager)
            }
            .help("Set trim in at the playhead (I)")
            Button("Set Out to Playhead", systemImage: "arrow.left.to.line") {
                model.setTrimOutAtPlayhead(undoManager: undoManager)
            }
            .help("Set trim out at the playhead (O)")
            Button("Reset Trim", systemImage: "arrow.counterclockwise") {
                model.resetTrim(undoManager: undoManager)
            }
            .disabled(!model.isTrimmed)
        }
    }

    @ViewBuilder
    private var trimSummaryRows: some View {
        LabeledContent("In") {
            Text(timecode(model.project.trimRange.startTime)).monospacedDigit()
        }
        LabeledContent("Out") {
            Text(timecode(model.project.trimRange.endTime)).monospacedDigit()
        }
        LabeledContent("Duration") {
            Text(timecode(model.trimmedDuration))
                .monospacedDigit()
                .fontWeight(.medium)
        }
    }

    // MARK: - Helpers

    private func timecode(_ seconds: Double) -> String {
        RecordingTransportBarView.formatTimecode(seconds)
    }

    /// Reads a project value and routes writes through an undoable model setter.
    private func binding<Value: Equatable>(
        _ keyPath: KeyPath<RecordingEditProject, Value>,
        set: @escaping (Value) -> Void
    ) -> Binding<Value> {
        Binding(
            get: { model.project[keyPath: keyPath] },
            set: { newValue in
                guard newValue != model.project[keyPath: keyPath] else { return }
                set(newValue)
            }
        )
    }

    private func backgroundSwatch(_ preset: RecordingFrameBackgroundPreset) -> some View {
        let isSelected = model.project.frameStyle.background == preset.background
        return Button {
            model.setFrameBackground(preset.background, undoManager: undoManager)
        } label: {
            RoundedRectangle(cornerRadius: 6)
                .fill(swatchStyle(for: preset.background))
                .frame(height: 24)
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(.separator, lineWidth: 0.5)
                }
                .padding(2)
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.accentColor, lineWidth: 2)
                    }
                }
        }
        .buttonStyle(.plain)
        .help(preset.title)
        .accessibilityLabel("\(preset.title) background")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func swatchStyle(for background: RecordingFrameStyle.Background) -> AnyShapeStyle {
        switch background {
        case let .solid(color):
            AnyShapeStyle(Color(red: color.red, green: color.green, blue: color.blue, opacity: color.alpha))
        case let .gradient(topLeading, bottomTrailing):
            AnyShapeStyle(
                LinearGradient(
                    colors: [
                        Color(red: topLeading.red, green: topLeading.green, blue: topLeading.blue, opacity: topLeading.alpha),
                        Color(red: bottomTrailing.red, green: bottomTrailing.green, blue: bottomTrailing.blue, opacity: bottomTrailing.alpha),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
        }
    }

    private func sliderRow(
        title: String,
        valueText: String,
        value: Binding<Double>,
        modelValue: Double,
        isDragging: Binding<Bool>,
        range: ClosedRange<Double>,
        step: Double,
        actionName: String,
        onPreviewChange: @escaping (Double) -> Void,
        onDiscreteChange: @escaping (Double) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(valueText)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Slider(value: value, in: range, step: step) {
                Text(title)
            } onEditingChanged: { isEditing in
                isDragging.wrappedValue = isEditing
                if isEditing {
                    model.beginInteractiveEdit()
                } else {
                    onPreviewChange(value.wrappedValue)
                    model.commitInteractiveEdit(actionName: actionName, undoManager: undoManager)
                    onFocusWorkspace()
                }
            }
            .labelsHidden()
            .accessibilityValue(valueText)
            .onChange(of: value.wrappedValue) { _, next in
                guard abs(next - modelValue) > 1e-9 else { return }
                if isDragging.wrappedValue {
                    onPreviewChange(next)
                } else {
                    onDiscreteChange(next)
                }
            }
        }
    }

    private func syncDraftsFromModel() {
        if let segment = model.selectedSegment, !isDraggingZoom {
            zoomLevelDraft = segment.zoomLevel
        }
        if !isDraggingPadding {
            paddingDraft = model.project.frameStyle.paddingFraction
        }
        if !isDraggingCornerRadius {
            cornerRadiusDraft = model.project.frameStyle.cornerRadius
        }
        if !isDraggingShadow {
            shadowRadiusDraft = model.project.frameStyle.shadowRadius
        }
    }
}
