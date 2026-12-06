import SwiftUI

/// Inspector sidebar for editing the selected zoom segment, global auto-zoom,
/// cursor style, frame presentation style, and trim range.
struct RecordingEditorInspectorView: View {
    let model: RecordingEditorModel
    @Environment(\.undoManager) private var undoManager

    @State private var zoomLevelDraft = RecordingTimelineEditor.defaultNewSegmentZoomLevel
    @State private var autoZoomDraft = true
    @State private var cursorSizeDraft: RecordingCursorSize = .large
    @State private var clickHighlightDraft = true
    @State private var hideIdleCursorDraft = true
    @State private var frameEnabledDraft = false
    @State private var paddingDraft = 0.06
    @State private var cornerRadiusDraft = 18.0
    @State private var shadowRadiusDraft = 24.0
    @State private var isDraggingZoom = false
    @State private var isDraggingPadding = false
    @State private var isDraggingCornerRadius = false
    @State private var isDraggingShadow = false

    private let backgroundColumns = [GridItem(.adaptive(minimum: 32, maximum: 40), spacing: 8)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                selectedSegmentSection
                Divider()
                globalZoomSection
                Divider()
                cursorStyleSection
                Divider()
                frameStyleSection
                Divider()
                trimSection
            }
            .padding(14)
        }
        .frame(width: 284)
        .clipped()
        .background(.regularMaterial)
        .onAppear(perform: syncDraftsFromModel)
        .onChange(of: model.project) { syncDraftsFromModel() }
        .onChange(of: model.selectedSegmentID) { syncDraftsFromModel() }
        .onChange(of: autoZoomDraft) { _, newValue in
            guard newValue != model.project.autoZoomEnabled else { return }
            model.setAutoZoomEnabled(newValue, undoManager: undoManager)
        }
        .onChange(of: cursorSizeDraft) { _, newValue in
            guard newValue != model.project.cursorStyle.size else { return }
            model.setCursorSize(newValue, undoManager: undoManager)
        }
        .onChange(of: clickHighlightDraft) { _, newValue in
            guard newValue != model.project.cursorStyle.showClickHighlight else { return }
            model.setClickHighlight(newValue, undoManager: undoManager)
        }
        .onChange(of: hideIdleCursorDraft) { _, newValue in
            guard newValue != model.project.cursorStyle.hideWhenIdle else { return }
            model.setHideIdleCursor(newValue, undoManager: undoManager)
        }
        .onChange(of: frameEnabledDraft) { _, newValue in
            guard newValue != model.project.frameStyle.isEnabled else { return }
            model.setFrameStyleEnabled(newValue, undoManager: undoManager)
        }
    }

    // MARK: - Selected Zoom Segment

    private var selectedSegmentSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Zoom Segment", systemImage: "magnifyingglass")
                .font(.headline)

            if let segment = model.selectedSegment {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Zoom Level")
                            .font(.callout)
                        Spacer()
                        Text("\(zoomLevelDraft.formatted(.number.precision(.fractionLength(1))))×")
                            .font(.callout)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    Slider(
                        value: $zoomLevelDraft,
                        in: RecordingTimelineEditor.minZoomLevel...RecordingTimelineEditor.maxZoomLevel,
                        step: 0.1
                    ) {
                        Text("Zoom Level")
                    } onEditingChanged: { isEditing in
                        isDraggingZoom = isEditing
                        if isEditing {
                            model.beginInteractiveEdit()
                        } else {
                            model.setSegmentZoomLevel(zoomLevelDraft, for: segment.id, undoManager: undoManager, isInteractive: true)
                            model.commitInteractiveEdit(actionName: "Change Zoom Level", undoManager: undoManager)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: zoomLevelDraft) { _, newValue in
                        guard abs(newValue - segment.zoomLevel) > 1e-9 else { return }
                        if isDraggingZoom {
                            model.setSegmentZoomLevel(newValue, for: segment.id, undoManager: undoManager, isInteractive: true)
                        } else {
                            model.setSegmentZoomLevel(newValue, for: segment.id, undoManager: undoManager, isInteractive: false)
                        }
                    }

                    HStack {
                        Text("Range")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(
                            "\(RecordingTransportBarView.formatTimecode(segment.startTime)) – \(RecordingTransportBarView.formatTimecode(segment.endTime))"
                        )
                        .font(.caption)
                        .monospacedDigit()
                    }

                    HStack {
                        Text("Focus Point")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(
                            "X \(segment.focus.x.formatted(.percent.precision(.fractionLength(0)))) · Y \(segment.focus.y.formatted(.percent.precision(.fractionLength(0))))"
                        )
                        .font(.caption)
                        .monospacedDigit()
                    }

                    Text("Click anywhere on the video preview to reposition focus.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button("Center Focus", systemImage: "scope") {
                            model.setSegmentFocus(.center, for: segment.id, undoManager: undoManager)
                        }
                        .controlSize(.small)

                        Spacer()

                        Button("Delete", systemImage: "trash", role: .destructive) {
                            model.deleteSegment(id: segment.id, undoManager: undoManager)
                        }
                        .controlSize(.small)
                    }
                }
            } else {
                Text("Select a block on the Zoom track to adjust its zoom level and focus point, or add one at the playhead.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Global Auto-Zoom

    private var globalZoomSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Auto-Zoom", systemImage: "sparkles")
                .font(.headline)

            Toggle("Enable Zoom", isOn: $autoZoomDraft)
                .controlSize(.small)

            Text(
                model.project.segments.isEmpty
                    ? "No zoom segments on the timeline."
                    : "\(model.project.segments.count) zoom \(model.project.segments.count == 1 ? "segment" : "segments") configured."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    // MARK: - Cursor Style

    private var cursorStyleSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Cursor", systemImage: "cursorarrow")
                .font(.headline)

            Picker("Cursor Size", selection: $cursorSizeDraft) {
                ForEach(RecordingCursorSize.allCases) { size in
                    Text(size.title).tag(size)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)

            Toggle("Click highlight ripple", isOn: $clickHighlightDraft)
                .controlSize(.small)

            Toggle("Hide cursor when idle", isOn: $hideIdleCursorDraft)
                .controlSize(.small)
        }
    }

    // MARK: - Frame Style

    private var frameStyleSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Frame Style", systemImage: "rectangle.inset.filled")
                .font(.headline)

            Toggle("Background frame & shadow", isOn: $frameEnabledDraft)
                .controlSize(.small)

            if model.project.frameStyle.isEnabled {
                LazyVGrid(columns: backgroundColumns, spacing: 8) {
                    ForEach(RecordingFrameBackgroundPreset.allCases) { preset in
                        backgroundSwatch(preset)
                    }
                }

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
                    title: "Corner Radius",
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

    private func backgroundSwatch(_ preset: RecordingFrameBackgroundPreset) -> some View {
        let isSelected = model.project.frameStyle.background == preset.background
        return Button {
            model.setFrameBackground(preset.background, undoManager: undoManager)
        } label: {
            RoundedRectangle(cornerRadius: 7)
                .fill(swatchStyle(for: preset.background))
                .frame(height: 26)
                .overlay {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(
                            isSelected ? Color.accentColor : Color.secondary.opacity(0.35),
                            lineWidth: isSelected ? 2.5 : 1
                        )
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
                    .font(.caption)
                Spacer()
                Text(valueText)
                    .font(.caption)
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
                }
            }
            .labelsHidden()
            .controlSize(.small)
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

    // MARK: - Trim Summary

    private var trimSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Trim", systemImage: "scissors")
                .font(.headline)

            HStack {
                Text("In / Out")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(
                    "\(RecordingTransportBarView.formatTimecode(model.project.trimRange.startTime)) – \(RecordingTransportBarView.formatTimecode(model.project.trimRange.endTime))"
                )
                .font(.caption)
                .monospacedDigit()
            }

            HStack {
                Text("Export Duration")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(RecordingTransportBarView.formatTimecode(model.trimmedDuration))
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
            }

            if model.isTrimmed {
                Button("Reset Trim", systemImage: "arrow.counterclockwise") {
                    model.resetTrim(undoManager: undoManager)
                }
                .controlSize(.small)
            }
        }
    }

    private func syncDraftsFromModel() {
        if let segment = model.selectedSegment, !isDraggingZoom {
            zoomLevelDraft = segment.zoomLevel
        }
        autoZoomDraft = model.project.autoZoomEnabled
        cursorSizeDraft = model.project.cursorStyle.size
        clickHighlightDraft = model.project.cursorStyle.showClickHighlight
        hideIdleCursorDraft = model.project.cursorStyle.hideWhenIdle
        frameEnabledDraft = model.project.frameStyle.isEnabled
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
