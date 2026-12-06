import SwiftUI

/// Video thumbnail filmstrip with trim dims, active trim frame, and draggable trim handles.
/// Subscribes to `model.trimRange` rather than `model.project` or `model.currentTime`, so playback
/// and zoom-segment drags do not re-evaluate the filmstrip.
struct RecordingTimelineVideoStripView: View {
    let model: RecordingEditorModel
    let tracksWidth: Double
    let height: Double
    let onFocusWorkspace: () -> Void
    let onUpdateSnapGuide: (Double?) -> Void
    @Environment(\.undoManager) private var undoManager

    @State private var trimStartDragOrigin: Double?
    @State private var trimEndDragOrigin: Double?
    /// Snap targets captured when a trim drag begins (trim preview moves the playhead while dragging).
    @State private var trimSnapTargets: [Double] = []
    @State private var hoveredTrimHandle: Bool?

    private var totalDuration: Double {
        max(0.001, model.totalDuration)
    }

    private var trimStartX: Double {
        (model.trimRange.startTime / totalDuration) * tracksWidth
    }

    private var trimEndX: Double {
        (model.trimRange.endTime / totalDuration) * tracksWidth
    }

    private var snapThresholdSeconds: Double {
        guard tracksWidth > 1 else { return 0 }
        return RecordingTimelineView.snapThresholdPoints / tracksWidth * totalDuration
    }

    var body: some View {
        #if MACSNAP_RENDER_METRICS
        let _ = RecordingEditorRenderMetrics.timelineVideoStripBody += 1
        #endif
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
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: height, maxHeight: height)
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
                            .frame(width: min(tracksWidth, max(0, trimStartX)), height: height)
                            .clipShape(.rect(topLeadingRadius: 6, bottomLeadingRadius: 6))
                            .allowsHitTesting(false)
                    }
                    if tracksWidth - trimEndX > 1 {
                        Rectangle()
                            .fill(.black.opacity(0.58))
                            .frame(width: min(tracksWidth, max(0, tracksWidth - trimEndX)), height: height)
                            .clipShape(.rect(bottomTrailingRadius: 6, topTrailingRadius: 6))
                            .padding(.leading, min(tracksWidth, max(0, trimEndX)))
                            .allowsHitTesting(false)
                    }

                    // Active trim window frame
                    let frameWidth = min(tracksWidth, max(24, trimEndX - trimStartX))
                    let frameMinX = min(max(0, trimStartX), max(0, tracksWidth - frameWidth))
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(.yellow, lineWidth: 3)
                        .frame(width: frameWidth, height: height)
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
        .frame(width: 12, height: height)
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
                            trimStartDragOrigin = model.trimRange.startTime
                        } else {
                            trimEndDragOrigin = model.trimRange.endTime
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
                    onUpdateSnapGuide(nil)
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
                isStart ? model.trimRange.startTime : model.trimRange.endTime
            )
        )
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? 0.25 : -0.25
            model.beginInteractiveEdit()
            if isStart {
                model.previewTrimStart(model.trimRange.startTime + step)
                model.commitInteractiveEdit(actionName: "Trim Start", undoManager: undoManager)
            } else {
                model.previewTrimEnd(model.trimRange.endTime + step)
                model.commitInteractiveEdit(actionName: "Trim End", undoManager: undoManager)
            }
        }
    }

    private func applySnap(_ time: Double, targets: [Double]) -> Double {
        let target = RecordingTimelineEditor.snap(time, to: targets, threshold: snapThresholdSeconds)
        onUpdateSnapGuide(target)
        return target ?? time
    }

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

    private func seekToX(_ x: Double, exact: Bool = false) {
        guard tracksWidth > 1 else { return }
        let fraction = min(max(x / tracksWidth, 0.0), 1.0)
        model.seek(to: fraction * totalDuration, exact: exact)
    }
}
