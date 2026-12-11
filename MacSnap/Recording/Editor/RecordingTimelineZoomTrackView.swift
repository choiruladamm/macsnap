import SwiftUI

/// Interactive zoom segment track. Isolated from `model.currentTime` so 30 Hz playback updates
/// never re-evaluate the segment track or individual `RecordingZoomSegmentBlockView` blocks.
struct RecordingTimelineZoomTrackView: View {
    let model: RecordingEditorModel
    let tracksWidth: Double
    let height: Double
    let onFocusWorkspace: () -> Void
    let onUpdateSnapGuide: (Double?) -> Void
    @Environment(\.undoManager) private var undoManager

    private var totalDuration: Double {
        max(0.001, model.totalDuration)
    }

    private var snapThresholdSeconds: Double {
        guard tracksWidth > 1 else { return 0 }
        return RecordingTimelineView.snapThresholdPoints / tracksWidth * totalDuration
    }

    var body: some View {
        #if MACSNAP_RENDER_METRICS
        let _ = RecordingEditorRenderMetrics.timelineZoomTrackBody += 1
        #endif
        RoundedRectangle(cornerRadius: 6)
            .fill(.quaternary.opacity(0.55))
            .frame(height: height)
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
                                isGlobalZoomEnabled: model.autoZoomEnabled,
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
                                    onUpdateSnapGuide(snapped.target)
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
                                    onUpdateSnapGuide(nil)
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

    private func segmentSnapTargets(excluding id: UUID) -> [Double] {
        RecordingTimelineEditor.snapTargets(
            in: model.project,
            playhead: model.currentTime,
            totalDuration: model.totalDuration,
            excludingSegment: id
        )
    }

    private func applySnap(_ time: Double, targets: [Double]) -> Double {
        let target = RecordingTimelineEditor.snap(time, to: targets, threshold: snapThresholdSeconds)
        onUpdateSnapGuide(target)
        return target ?? time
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
        model.seek(
            to: RecordingTimelineZoomGeometry.time(forX: x, totalDuration: totalDuration, contentWidth: tracksWidth),
            exact: exact
        )
    }
}
