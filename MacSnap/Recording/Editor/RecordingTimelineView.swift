import SwiftUI

/// Multi-track timeline displaying a time ruler, thumbnail strip with trim handles,
/// audio waveform track, interactive zoom segment track, and draggable playhead.
struct RecordingTimelineView: View {
    let model: RecordingEditorModel
    @Environment(\.undoManager) private var undoManager

    @State private var tracksWidth = 600.0
    @State private var trimStartDragOrigin: Double?
    @State private var trimEndDragOrigin: Double?

    private static let labelColumnWidth = 64.0
    private static let rulerHeight = 22.0
    private static let videoTrackHeight = 48.0
    private static let audioTrackHeight = 28.0
    private static let zoomTrackHeight = 34.0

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
                ZStack(alignment: .topLeading) {
                    VStack(spacing: 6) {
                        rulerTrack
                        videoStripTrack
                        audioWaveformTrack
                        zoomSegmentsTrack
                    }
                    .onGeometryChange(for: Double.self) { proxy in
                        max(1.0, Double(proxy.size.width))
                    } action: { width in
                        tracksWidth = width
                    }

                    playheadOverlay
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
        let tickInterval = Self.tickInterval(for: totalDuration, width: tracksWidth)
        let tickCount = max(1, Int(floor(totalDuration / tickInterval)))

        return ZStack(alignment: .bottomLeading) {
            Canvas { context, size in
                var seconds = 0.0
                while seconds <= totalDuration + 0.001 {
                    let x = (seconds / totalDuration) * Double(size.width)
                    let rect = CGRect(x: x, y: Double(size.height) - 7, width: 1, height: 7)
                    context.fill(Path(rect), with: .color(.secondary.opacity(0.45)))
                    seconds += tickInterval
                }
            }

            ForEach(0...tickCount, id: \.self) { index in
                let seconds = Double(index) * tickInterval
                if seconds <= totalDuration + 0.01 {
                    let x = (seconds / totalDuration) * tracksWidth
                    if x < tracksWidth - 30 {
                        Text(RecordingTransportBarView.formatTimecode(seconds))
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .offset(x: x + 3, y: -8)
                    }
                }
            }
        }
        .frame(height: Self.rulerHeight)
        .contentShape(.rect)
        .gesture(scrubGesture)
        .accessibilityLabel("Timeline scrubber")
        .accessibilityValue(RecordingTransportBarView.formatTimecode(model.currentTime))
    }

    // MARK: - Video Strip + Trim Handles

    private var videoStripTrack: some View {
        ZStack(alignment: .leading) {
            // Thumbnail filmstrip (overlay on Color.clear prevents image aspect ratio from expanding track width)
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
            .frame(height: Self.videoTrackHeight)
            .clipShape(.rect(cornerRadius: 6))
            .contentShape(.rect)
            .gesture(scrubGesture)

            // Dimmed regions outside trim range
            if trimStartX > 1 {
                Rectangle()
                    .fill(.black.opacity(0.58))
                    .frame(width: max(0, trimStartX), height: Self.videoTrackHeight)
                    .clipShape(.rect(topLeadingRadius: 6, bottomLeadingRadius: 6))
                    .allowsHitTesting(false)
            }
            if tracksWidth - trimEndX > 1 {
                Rectangle()
                    .fill(.black.opacity(0.58))
                    .frame(width: max(0, tracksWidth - trimEndX), height: Self.videoTrackHeight)
                    .clipShape(.rect(bottomTrailingRadius: 6, topTrailingRadius: 6))
                    .offset(x: trimEndX)
                    .allowsHitTesting(false)
            }

            // Active trim window frame
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(.yellow, lineWidth: 2)
                .frame(width: max(12, trimEndX - trimStartX), height: Self.videoTrackHeight)
                .offset(x: trimStartX)
                .allowsHitTesting(false)

            // Leading trim handle
            trimHandle(isStart: true)
                .offset(x: max(0, trimStartX - 6))

            // Trailing trim handle
            trimHandle(isStart: false)
                .offset(x: min(max(0, tracksWidth - 12), trimEndX - 6))
        }
        .frame(height: Self.videoTrackHeight)
    }

    private func trimHandle(isStart: Bool) -> some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(.yellow)
            .frame(width: 12, height: Self.videoTrackHeight)
            .overlay {
                Capsule()
                    .fill(.black.opacity(0.55))
                    .frame(width: 2.5, height: 18)
            }
            .contentShape(.rect)
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        guard tracksWidth > 1 else { return }
                        if isStart {
                            if trimStartDragOrigin == nil {
                                model.beginInteractiveEdit()
                                trimStartDragOrigin = model.project.trimRange.startTime
                            }
                            let delta = (Double(value.translation.width) / tracksWidth) * totalDuration
                            model.previewTrimStart((trimStartDragOrigin ?? 0.0) + delta)
                        } else {
                            if trimEndDragOrigin == nil {
                                model.beginInteractiveEdit()
                                trimEndDragOrigin = model.project.trimRange.endTime
                            }
                            let delta = (Double(value.translation.width) / tracksWidth) * totalDuration
                            model.previewTrimEnd((trimEndDragOrigin ?? totalDuration) + delta)
                        }
                    }
                    .onEnded { _ in
                        if isStart {
                            trimStartDragOrigin = nil
                            model.commitInteractiveEdit(actionName: "Trim Start", undoManager: undoManager)
                        } else {
                            trimEndDragOrigin = nil
                            model.commitInteractiveEdit(actionName: "Trim End", undoManager: undoManager)
                        }
                    }
            )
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

            if model.waveformSamples.isEmpty {
                Text(model.hasAudioTrack ? "Loading audio…" : "No audio track")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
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
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6)
                .fill(.quaternary.opacity(0.55))
                .contentShape(.rect)
                .onTapGesture(coordinateSpace: .local) { location in
                    model.selectSegment(nil)
                    seekToX(Double(location.x))
                }

            if model.project.segments.isEmpty {
                Text("No zoom segments — click “Add Zoom” to insert one at the playhead")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .allowsHitTesting(false)
            } else {
                ForEach(model.project.segments) { segment in
                    RecordingZoomSegmentBlockView(
                        segment: segment,
                        isSelected: model.selectedSegmentID == segment.id,
                        isGlobalZoomEnabled: model.project.autoZoomEnabled,
                        trackWidth: tracksWidth,
                        totalDuration: totalDuration,
                        onSelect: {
                            model.selectSegment(segment.id)
                            if !segment.contains(time: model.currentTime) {
                                let segmentLength = max(0.0, segment.endTime - segment.startTime)
                                model.seek(to: segment.startTime + min(0.3, segmentLength * 0.5), exact: true)
                            }
                        },
                        onBeginDrag: {
                            model.beginInteractiveEdit()
                        },
                        onMove: { newStart in
                            model.previewMoveSegment(id: segment.id, toStartTime: newStart)
                        },
                        onResizeStart: { newStart in
                            model.previewResizeSegmentStart(id: segment.id, to: newStart)
                        },
                        onResizeEnd: { newEnd in
                            model.previewResizeSegmentEnd(id: segment.id, to: newEnd)
                        },
                        onCommitDrag: { actionName in
                            model.commitInteractiveEdit(actionName: actionName, undoManager: undoManager)
                        },
                        onDelete: {
                            model.deleteSegment(id: segment.id, undoManager: undoManager)
                        },
                        onResetFocus: {
                            model.setSegmentFocus(.center, for: segment.id, undoManager: undoManager)
                        }
                    )
                }
            }
        }
        .frame(height: Self.zoomTrackHeight)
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

    // MARK: - Scrubbing

    private var scrubGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                model.pause()
                seekToX(Double(value.location.x))
            }
            .onEnded { value in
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
