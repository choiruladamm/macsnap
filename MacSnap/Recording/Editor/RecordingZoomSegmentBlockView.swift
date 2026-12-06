import SwiftUI

/// Individual draggable and edge-resizable zoom segment block on the timeline zoom track.
struct RecordingZoomSegmentBlockView: View {
    let segment: ZoomSegment
    let isSelected: Bool
    let isGlobalZoomEnabled: Bool
    let trackWidth: Double
    let totalDuration: Double
    let onSelect: () -> Void
    let onBeginDrag: () -> Void
    let onMove: (Double) -> Void
    let onResizeStart: (Double) -> Void
    let onResizeEnd: (Double) -> Void
    let onCommitDrag: (String) -> Void
    let onDelete: () -> Void
    let onResetFocus: () -> Void

    static let height = RecordingZoomTrackGeometry.blockHeight
    private static let cornerRadius = 6.0

    @State private var dragStartSegmentStart: Double?
    @State private var dragStartSegmentEnd: Double?
    @State private var isHovered = false
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var blockFrame: RecordingZoomTrackGeometry.BlockFrame {
        RecordingZoomTrackGeometry.blockFrame(
            for: segment,
            trackWidth: trackWidth,
            totalDuration: totalDuration
        )
    }

    var body: some View {
        #if MACSNAP_RENDER_METRICS
        let _ = RecordingEditorRenderMetrics.zoomSegmentBlockBody += 1
        #endif
        let frame = blockFrame
        let handleWidth = RecordingZoomTrackGeometry.resizeHandleWidth(forBlockWidth: frame.width)
        let labelLayout = RecordingZoomTrackGeometry.segmentLabelLayout(forBlockWidth: frame.width)

        ZStack {
            RoundedRectangle(cornerRadius: Self.cornerRadius)
                .fill(fillStyle)
                .overlay {
                    RoundedRectangle(cornerRadius: Self.cornerRadius)
                        .strokeBorder(strokeStyle, lineWidth: strokeLineWidth)
                }

            segmentLabel(layout: labelLayout, blockWidth: frame.width)
                .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary.opacity(0.85)))
                .padding(.horizontal, labelLayout == .iconOnly ? 2 : 6)
                .allowsHitTesting(false)

            HStack(spacing: 0) {
                resizeHandle(edge: .leading, width: handleWidth)
                Spacer(minLength: 0)
                resizeHandle(edge: .trailing, width: handleWidth)
            }
        }
        .frame(width: frame.width, height: Self.height)
        .opacity(isGlobalZoomEnabled ? 1.0 : 0.42)
        .contentShape(.rect(cornerRadius: Self.cornerRadius))
        .onHover { isHovered = $0 }
        .onTapGesture(perform: onSelect)
        .gesture(moveDragGesture)
        .contextMenu {
            Button("Center Focus", systemImage: "scope", action: onResetFocus)
            Divider()
            Button("Delete Zoom Segment", systemImage: "trash", role: .destructive, action: onDelete)
        }
        .help("\(segment.sourceTitle) · drag to move, drag edges to resize")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(segment.sourceTitle), \(segment.zoomLevel.formatted(.number.precision(.fractionLength(1))))x, from \(RecordingTransportBarView.formatTimecode(segment.startTime)) to \(RecordingTransportBarView.formatTimecode(segment.endTime))"
        )
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, onSelect)
        .accessibilityAction(named: "Delete Zoom Segment", onDelete)
        // Position via leading padding after all hit-testing and accessibility modifiers so
        // pointer hits, hover tracking, tooltips, and context menus align with the drawn block.
        .padding(.leading, frame.minX)
    }

    @ViewBuilder
    private func segmentLabel(
        layout: RecordingZoomTrackGeometry.SegmentLabelLayout,
        blockWidth: Double
    ) -> some View {
        switch layout {
        case .none:
            EmptyView()
        case .iconOnly:
            Image(systemName: segment.sourceSymbol)
                .font(.caption2)
                .accessibilityHidden(true)
        case .zoomOnly:
            Text("\(segment.zoomLevel.formatted(.number.precision(.fractionLength(1))))×")
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
        case .iconAndZoom:
            HStack(spacing: 4) {
                Image(systemName: segment.sourceSymbol)
                    .font(.caption2)
                    .accessibilityHidden(true)
                Text("\(segment.zoomLevel.formatted(.number.precision(.fractionLength(1))))×")
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                if isSelected && differentiateWithoutColor && blockWidth >= RecordingZoomTrackGeometry.selectionBadgeMinWidth {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .accessibilityHidden(true)
                }
            }
        }
    }

    private var moveDragGesture: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { value in
                guard totalDuration > 0, trackWidth > 1 else { return }
                if dragStartSegmentStart == nil {
                    onSelect()
                    onBeginDrag()
                    dragStartSegmentStart = segment.startTime
                }
                let deltaSeconds = (Double(value.translation.width) / trackWidth) * totalDuration
                let targetStart = (dragStartSegmentStart ?? segment.startTime) + deltaSeconds
                onMove(targetStart)
            }
            .onEnded { _ in
                dragStartSegmentStart = nil
                onCommitDrag("Move Zoom Segment")
            }
    }

    private var isIncreasedContrast: Bool {
        colorSchemeContrast == .increased
    }

    private var fillStyle: Color {
        if isSelected {
            Color.accentColor
        } else if isHovered {
            Color.accentColor.opacity(isIncreasedContrast ? 0.42 : 0.32)
        } else {
            Color.accentColor.opacity(isIncreasedContrast ? 0.3 : 0.2)
        }
    }

    private var strokeStyle: Color {
        if isSelected {
            isIncreasedContrast ? .white : Color.accentColor.mix(with: .white, by: 0.35)
        } else if isIncreasedContrast {
            Color.accentColor.opacity(isHovered ? 1.0 : 0.85)
        } else {
            Color.accentColor.opacity(isHovered ? 0.8 : 0.5)
        }
    }

    private var strokeLineWidth: Double {
        if isSelected {
            2
        } else {
            isIncreasedContrast ? 1.5 : 1
        }
    }

    private enum Edge {
        case leading
        case trailing
    }

    private func resizeHandle(edge: Edge, width: Double) -> some View {
        Capsule()
            .fill(isSelected ? AnyShapeStyle(.white.opacity(0.95)) : AnyShapeStyle(Color.accentColor.opacity(isIncreasedContrast ? 0.95 : 0.75)))
            .frame(width: 3, height: 12)
            .opacity(isSelected || isHovered ? 1 : 0)
            .frame(width: width, height: Self.height)
            .contentShape(.rect)
            .pointerStyle(.frameResize(position: edge == .leading ? .leading : .trailing))
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        guard totalDuration > 0, trackWidth > 1 else { return }
                        if dragStartSegmentStart == nil {
                            onSelect()
                            onBeginDrag()
                            dragStartSegmentStart = segment.startTime
                            dragStartSegmentEnd = segment.endTime
                        }
                        let deltaSeconds = (Double(value.translation.width) / trackWidth) * totalDuration
                        switch edge {
                        case .leading:
                            let nextStart = (dragStartSegmentStart ?? segment.startTime) + deltaSeconds
                            onResizeStart(nextStart)
                        case .trailing:
                            let nextEnd = (dragStartSegmentEnd ?? segment.endTime) + deltaSeconds
                            onResizeEnd(nextEnd)
                        }
                    }
                    .onEnded { _ in
                        dragStartSegmentStart = nil
                        dragStartSegmentEnd = nil
                        onCommitDrag("Resize Zoom Segment")
                    }
            )
    }
}

extension ZoomSegment {
    var sourceSymbol: String {
        switch source {
        case .click: "cursorarrow.click.2"
        case .typing: "keyboard"
        case .dwell: "cursorarrow.motionlines"
        case .scroll: "arrow.up.and.down"
        case .drag: "hand.draw"
        case .manual: "plus.magnifyingglass"
        }
    }

    var sourceTitle: String {
        switch source {
        case .click: "Click zoom"
        case .typing: "Typing zoom"
        case .dwell: "Hover zoom"
        case .scroll: "Scroll zoom"
        case .drag: "Drag zoom"
        case .manual: "Manual zoom"
        }
    }
}
