import AppKit
import SwiftUI

/// Multi-track timeline displaying a time ruler, thumbnail strip with trim handles,
/// audio waveform track, interactive zoom segment track, and draggable playhead.
struct RecordingTimelineView: View {
    let model: RecordingEditorModel
    let onFocusWorkspace: () -> Void
    @Environment(\.undoManager) private var undoManager

    init(model: RecordingEditorModel, onFocusWorkspace: @escaping () -> Void = {}) {
        self.model = model
        self.onFocusWorkspace = onFocusWorkspace
    }

    @State private var tracksWidth = 0.0
    @State private var trimStartDragOrigin: Double?
    @State private var trimEndDragOrigin: Double?
    @State private var snapGuideTime: Double?
    /// Snap targets captured when a trim drag begins (trim preview moves the playhead while dragging).
    @State private var trimSnapTargets: [Double] = []
    @State private var hoveredTrimHandle: Bool?

    private static let labelColumnWidth = 64.0
    private static let rulerHeight = 22.0
    private static let videoTrackHeight = 48.0
    private static let audioTrackHeight = 28.0
    private static let zoomTrackHeight = 34.0
    /// Pointer distance within which drags snap to the playhead, trim, and segment edges.
    static let snapThresholdPoints = 8.0

    private var totalDuration: Double {
        max(0.001, model.totalDuration)
    }

    private var trimStartX: Double {
        (model.project.trimRange.startTime / totalDuration) * tracksWidth
    }

    private var trimEndX: Double {
        (model.project.trimRange.endTime / totalDuration) * tracksWidth
    }

    private var playheadX: Double {
        min(max((model.currentTime / totalDuration) * tracksWidth, 0.0), tracksWidth)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                // Track headers column
                VStack(spacing: 6) {
                    Color.clear
                        .frame(height: Self.rulerHeight)

                    trackHeader(title: "Video", systemImage: "film", height: Self.videoTrackHeight)
                    trackHeader(title: "Audio", systemImage: "waveform", height: Self.audioTrackHeight)
                    trackHeader(title: "Zoom", systemImage: "magnifyingglass", height: Self.zoomTrackHeight)
                }
                .frame(width: Self.labelColumnWidth)
                .padding(.trailing, 8)

                // Interactive timeline tracks area
                VStack(spacing: 6) {
                    rulerTrack
                    videoStripTrack
                    audioWaveformTrack
                    zoomSegmentsTrack
                }
                .frame(minWidth: 0, maxWidth: .infinity)
                .onGeometryChange(for: Double.self) { proxy in
                    max(0.0, Double(proxy.size.width))
                } action: { width in
                    tracksWidth = width
                }
                .overlay(alignment: .topLeading) {
                    if tracksWidth > 1 {
                        snapGuideOverlay
                        playheadOverlay
                    }
                }
            }
        }
        .padding(12)
        .background(.regularMaterial, in: .rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.separator, lineWidth: 1)
        }
    }

    private func trackHeader(title: String, systemImage: String, height: Double) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .frame(height: height)
    }

    // MARK: - Ruler

    private var rulerTrack: some View {
        let tickInterval = Self.tickInterval(for: totalDuration, width: max(1.0, tracksWidth))
        let tickCount = max(1, Int(floor(totalDuration / tickInterval)))

        return Canvas { context, size in
            guard size.width > 1 else { return }
            var seconds = 0.0
            while seconds <= totalDuration + 0.001 {
                let x = (seconds / totalDuration) * Double(size.width)
                let rect = CGRect(x: x, y: Double(size.height) - 7, width: 1, height: 7)
                context.fill(Path(rect), with: .color(.secondary.opacity(0.45)))
                seconds += tickInterval
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: Self.rulerHeight, maxHeight: Self.rulerHeight)
        .overlay(alignment: .bottomLeading) {
            if tracksWidth > 1 {
                ZStack(alignment: .bottomLeading) {
                    ForEach(0...tickCount, id: \.self) { index in
                        let seconds = Double(index) * tickInterval
                        if seconds <= totalDuration + 0.01 {
                            let x = (seconds / totalDuration) * tracksWidth
                            if x < tracksWidth - 36 {
                                Text(RecordingTransportBarView.formatTimecode(seconds))
                                    .font(.caption2)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .offset(x: x + 3, y: -8)
                            }
                        }
                    }
                }
                .allowsHitTesting(false)
            }
        }
        .clipped()
        .contentShape(.rect)
        .gesture(scrubGesture)
        .accessibilityLabel("Timeline scrubber")
        .accessibilityValue(RecordingTransportBarView.formatTimecode(model.currentTime))
    }

    // MARK: - Video Strip + Trim Handles

    private var videoStripTrack: some View {
        // Thumbnail filmstrip drives layout width flexibly; trim dims, active border, and handles live in
        // an overlay so their tracksWidth-derived frames never feed back and prevent shrinking at min size.
        HStack(spacing: 0) {
            if model.thumbnails.isEmpty {
                Rectangle()
                    .fill(.quaternary)
                    .overlay {
                        if model.isLoadingMedia {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
            } else {
                ForEach(Array(model.thumbnails.enumerated()), id: \.offset) { _, image in
                    Color.clear
                        .overlay {
                            Image(decorative: image, scale: 1.0)
                                .resizable()
                                .scaledToFill()
                        }
                        .clipped()
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: Self.videoTrackHeight, maxHeight: Self.videoTrackHeight)
        .clipShape(.rect(cornerRadius: 6))
        .contentShape(.rect)
        .gesture(scrubGesture)
        .overlay(alignment: .leading) {
            if tracksWidth > 1 {
                ZStack(alignment: .leading) {
                    // Dimmed regions outside trim range
                    if trimStartX > 1 {
                        Rectangle()
                            .fill(.black.opacity(0.58))
                            .frame(width: min(tracksWidth, max(0, trimStartX)), height: Self.videoTrackHeight)
                            .clipShape(.rect(topLeadingRadius: 6, bottomLeadingRadius: 6))
                            .allowsHitTesting(false)
                    }
                    if tracksWidth - trimEndX > 1 {
                        Rectangle()
                            .fill(.black.opacity(0.58))
                            .frame(width: min(tracksWidth, max(0, tracksWidth - trimEndX)), height: Self.videoTrackHeight)
                            .clipShape(.rect(bottomTrailingRadius: 6, topTrailingRadius: 6))
                            .padding(.leading, min(tracksWidth, max(0, trimEndX)))
                            .allowsHitTesting(false)
                    }

                    // Active trim window frame
                    let frameWidth = min(tracksWidth, max(24, trimEndX - trimStartX))
                    let frameMinX = min(max(0, trimStartX), max(0, tracksWidth - frameWidth))
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(.yellow, lineWidth: 3)
                        .frame(width: frameWidth, height: Self.videoTrackHeight)
                        .padding(.leading, frameMinX)
                        .allowsHitTesting(false)

                    // Leading trim handle (positioned via leading padding so hit area stays aligned)
                    trimHandle(isStart: true)
                        .padding(.leading, min(max(0, trimStartX), max(0, tracksWidth - 24)))

                    // Trailing trim handle
                    trimHandle(isStart: false)
                        .padding(.leading, min(max(12, trimEndX - 12), max(12, tracksWidth - 12)))
                }
            }
        }
    }

    private func trimHandle(isStart: Bool) -> some View {
        let isHovered = hoveredTrimHandle == isStart
        let isActive = model.isTrimSelected || (isStart ? trimStartDragOrigin != nil : trimEndDragOrigin != nil)
        return UnevenRoundedRectangle(
            topLeadingRadius: isStart ? 6 : 0,
            bottomLeadingRadius: isStart ? 6 : 0,
            bottomTrailingRadius: isStart ? 0 : 6,
            topTrailingRadius: isStart ? 0 : 6
        )
        .fill(isHovered || isActive ? Color.yellow.mix(with: .orange, by: 0.25) : Color.yellow)
        .frame(width: 12, height: Self.videoTrackHeight)
        .overlay {
            Image(systemName: isStart ? "chevron.compact.left" : "chevron.compact.right")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.black.opacity(0.7))
                .accessibilityHidden(true)
        }
        .onHover { inside in
            hoveredTrimHandle = inside ? isStart : (hoveredTrimHandle == isStart ? nil : hoveredTrimHandle)
        }
        .pointerStyle(.frameResize(position: isStart ? .leading : .trailing))
        .help(isStart ? "Trim start · I sets in at playhead" : "Trim end · O sets out at playhead")
            .contentShape(.rect)
            .gesture(
                // Global space: the handle moves with the drag, so local translation would feed back and jitter.
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        guard tracksWidth > 1 else { return }
                        let delta = (Double(value.translation.width) / tracksWidth) * totalDuration
                        if trimStartDragOrigin == nil && trimEndDragOrigin == nil {
                            onFocusWorkspace()
                            // Trim edges snap to the playhead and zoom segment edges, captured before the drag moves the playhead.
                            trimSnapTargets = [model.currentTime] + model.project.segments.flatMap { [$0.startTime, $0.endTime] }
                            model.selectTrim()
                            model.beginInteractiveEdit()
                            if isStart {
                                trimStartDragOrigin = model.project.trimRange.startTime
                            } else {
                                trimEndDragOrigin = model.project.trimRange.endTime
                            }
                        }
                        if isStart {
                            let raw = (trimStartDragOrigin ?? 0.0) + delta
                            model.previewTrimStart(applySnap(raw, targets: trimSnapTargets))
                        } else {
                            let raw = (trimEndDragOrigin ?? totalDuration) + delta
                            model.previewTrimEnd(applySnap(raw, targets: trimSnapTargets))
                        }
                    }
                    .onEnded { _ in
                        snapGuideTime = nil
                        if isStart {
                            trimStartDragOrigin = nil
                            model.commitInteractiveEdit(actionName: "Trim Start", undoManager: undoManager)
                        } else {
                            trimEndDragOrigin = nil
                            model.commitInteractiveEdit(actionName: "Trim End", undoManager: undoManager)
                        }
                    }
            )
            .onTapGesture {
                onFocusWorkspace()
                model.selectTrim()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(isStart ? "Trim start handle" : "Trim end handle")
            .accessibilityValue(
                RecordingTransportBarView.formatTimecode(
                    isStart ? model.project.trimRange.startTime : model.project.trimRange.endTime
                )
            )
            .accessibilityAdjustableAction { direction in
                let step = direction == .increment ? 0.25 : -0.25
                model.beginInteractiveEdit()
                if isStart {
                    model.previewTrimStart(model.project.trimRange.startTime + step)
                    model.commitInteractiveEdit(actionName: "Trim Start", undoManager: undoManager)
                } else {
                    model.previewTrimEnd(model.project.trimRange.endTime + step)
                    model.commitInteractiveEdit(actionName: "Trim End", undoManager: undoManager)
                }
            }
    }

    // MARK: - Audio Waveform

    private var audioWaveformTrack: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6)
                .fill(.quaternary.opacity(0.55))

            if !model.hasAudioTrack {
                Label("No audio", systemImage: "speaker.slash")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if model.waveformSamples.isEmpty {
                Text("Loading audio…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Canvas { context, size in
                    let samples = model.waveformSamples
                    guard !samples.isEmpty else { return }
                    let width = Double(size.width)
                    let height = Double(size.height)
                    let midY = height * 0.5
                    let step = width / Double(samples.count)
                    let barWidth = max(1.0, step * 0.68)

                    for (index, amplitude) in samples.enumerated() {
                        let x = Double(index) * step
                        let timeFraction = (Double(index) + 0.5) / Double(samples.count)
                        let seconds = timeFraction * totalDuration
                        let insideTrim = model.project.trimRange.contains(seconds)
                        let barHeight = max(2.0, Double(amplitude) * (height - 6.0))
                        let rect = CGRect(
                            x: x,
                            y: midY - barHeight * 0.5,
                            width: barWidth,
                            height: barHeight
                        )
                        let color: Color = insideTrim ? .accentColor.opacity(0.65) : .secondary.opacity(0.28)
                        context.fill(Path(roundedRect: rect, cornerRadius: barWidth * 0.5), with: .color(color))
                    }
                }
                .padding(.horizontal, 2)
            }
        }
        .frame(height: Self.audioTrackHeight)
        .contentShape(.rect)
        .gesture(scrubGesture)
        .accessibilityHidden(true)
    }

    // MARK: - Zoom Segment Track

    private var zoomSegmentsTrack: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(.quaternary.opacity(0.55))
            .frame(height: Self.zoomTrackHeight)
            .contentShape(.rect)
            .gesture(zoomTrackScrubGesture)
            .overlay(alignment: .leading) {
                if model.project.segments.isEmpty {
                    Text("No zoom segments yet — press Add Zoom or \(RecordingEditorModel.autoDetectTitle)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .allowsHitTesting(false)
                } else {
                    ZStack(alignment: .leading) {
                        ForEach(model.project.segments) { segment in
                            RecordingZoomSegmentBlockView(
                                segment: segment,
                                isSelected: model.selectedSegmentID == segment.id,
                                isGlobalZoomEnabled: model.project.autoZoomEnabled,
                                trackWidth: tracksWidth,
                                totalDuration: totalDuration,
                                onSelect: {
                                    onFocusWorkspace()
                                    model.selectSegment(segment.id)
                                    if !segment.contains(time: model.currentTime) {
                                        let segmentLength = max(0.0, segment.endTime - segment.startTime)
                                        model.seek(to: segment.startTime + min(0.3, segmentLength * 0.5), exact: true)
                                    }
                                },
                                onBeginDrag: {
                                    onFocusWorkspace()
                                    model.beginInteractiveEdit()
                                },
                                onMove: { newStart in
                                    let snapped = RecordingTimelineEditor.snapMove(
                                        start: newStart,
                                        length: segment.endTime - segment.startTime,
                                        to: segmentSnapTargets(excluding: segment.id),
                                        threshold: snapThresholdSeconds
                                    )
                                    updateSnapGuide(snapped.target)
                                    model.previewMoveSegment(id: segment.id, toStartTime: snapped.start)
                                },
                                onResizeStart: { newStart in
                                    let snapped = applySnap(newStart, targets: segmentSnapTargets(excluding: segment.id))
                                    model.previewResizeSegmentStart(id: segment.id, to: snapped)
                                },
                                onResizeEnd: { newEnd in
                                    let snapped = applySnap(newEnd, targets: segmentSnapTargets(excluding: segment.id))
                                    model.previewResizeSegmentEnd(id: segment.id, to: snapped)
                                },
                                onCommitDrag: { actionName in
                                    snapGuideTime = nil
                                    model.commitInteractiveEdit(actionName: actionName, undoManager: undoManager)
                                },
                                onDelete: {
                                    onFocusWorkspace()
                                    model.deleteSegment(id: segment.id, undoManager: undoManager)
                                },
                                onResetFocus: {
                                    onFocusWorkspace()
                                    model.setSegmentFocus(.center, for: segment.id, undoManager: undoManager)
                                }
                            )
                        }
                    }
                }
            }
    }

    // MARK: - Playhead

    private var playheadOverlay: some View {
        let totalHeight = Self.rulerHeight + Self.videoTrackHeight + Self.audioTrackHeight + Self.zoomTrackHeight + 18.0
        return VStack(spacing: 0) {
            Capsule()
                .fill(.red)
                .frame(width: 10, height: 10)
            Rectangle()
                .fill(.red)
                .frame(width: 2, height: max(20, totalHeight - 10))
        }
        .offset(x: playheadX - 5)
        .allowsHitTesting(false)
    }

    // MARK: - Snapping

    private var snapThresholdSeconds: Double {
        guard tracksWidth > 1 else { return 0 }
        return Self.snapThresholdPoints / tracksWidth * totalDuration
    }

    private func segmentSnapTargets(excluding id: UUID) -> [Double] {
        RecordingTimelineEditor.snapTargets(
            in: model.project,
            playhead: model.currentTime,
            totalDuration: model.totalDuration,
            excludingSegment: id
        )
    }

    /// Returns `time` snapped to the nearest target within the threshold and updates the guide line.
    private func applySnap(_ time: Double, targets: [Double]) -> Double {
        let target = RecordingTimelineEditor.snap(time, to: targets, threshold: snapThresholdSeconds)
        updateSnapGuide(target)
        return target ?? time
    }

    /// Shows the snap guide and plays a light alignment haptic each time a new target engages.
    private func updateSnapGuide(_ target: Double?) {
        if let target, target != snapGuideTime {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        snapGuideTime = target
    }

    @ViewBuilder
    private var snapGuideOverlay: some View {
        if let snapGuideTime {
            let totalHeight = Self.rulerHeight + Self.videoTrackHeight + Self.audioTrackHeight + Self.zoomTrackHeight + 18.0
            Rectangle()
                .fill(Color.orange)
                .frame(width: 1, height: totalHeight)
                .offset(x: (snapGuideTime / totalDuration) * tracksWidth)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    // MARK: - Scrubbing

    private var scrubGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                onFocusWorkspace()
                model.pause()
                seekToX(Double(value.location.x))
            }
            .onEnded { value in
                seekToX(Double(value.location.x), exact: true)
            }
    }

    private var zoomTrackScrubGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                onFocusWorkspace()
                if model.selectedSegmentID != nil || model.isTrimSelected {
                    model.clearSelection()
                }
                model.pause()
                seekToX(Double(value.location.x))
            }
            .onEnded { value in
                if model.selectedSegmentID != nil || model.isTrimSelected {
                    model.clearSelection()
                }
                seekToX(Double(value.location.x), exact: true)
            }
    }

    private func seekToX(_ x: Double, exact: Bool = false) {
        guard tracksWidth > 1 else { return }
        let fraction = min(max(x / tracksWidth, 0.0), 1.0)
        model.seek(to: fraction * totalDuration, exact: exact)
    }

    private static func tickInterval(for duration: Double, width: Double) -> Double {
        let desiredTickCount = max(2.0, width / 95.0)
        let rawStep = duration / desiredTickCount
        let niceSteps: [Double] = [0.5, 1, 2, 5, 10, 15, 30, 60, 120]
        return niceSteps.first { $0 >= rawStep } ?? 120.0
    }
}
