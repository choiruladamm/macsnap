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

    @State private var dragStartSegmentStart: Double?
    @State private var dragStartSegmentEnd: Double?
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    private var blockWidth: Double {
        guard totalDuration > 0 else { return 0 }
        let segmentLength = max(0.0, segment.endTime - segment.startTime)
        return max(18.0, (segmentLength / totalDuration) * trackWidth)
    }

    private var leadingOffset: Double {
        guard totalDuration > 0 else { return 0 }
        return (segment.startTime / totalDuration) * trackWidth
    }

    private var sourceSymbol: String {
        switch segment.source {
        case .click: "cursorarrow.click.2"
        case .typing: "keyboard"
        case .dwell: "cursorarrow.motionlines"
        case .scroll: "arrow.up.and.down"
        case .drag: "hand.draw"
        case .manual: "plus.magnifyingglass"
        }
    }

    private var sourceTitle: String {
        switch segment.source {
        case .click: "Click zoom"
        case .typing: "Typing zoom"
        case .dwell: "Hover zoom"
        case .scroll: "Scroll zoom"
        case .drag: "Drag zoom"
        case .manual: "Manual zoom"
        }
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6)
                .fill(fillStyle)
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(
                            isSelected ? Color.accentColor : Color.accentColor.opacity(0.45),
                            lineWidth: isSelected ? 2 : 1
                        )
                }

            HStack(spacing: 4) {
                if blockWidth >= 52 {
                    Image(systemName: sourceSymbol)
                        .font(.caption2)
                        .accessibilityHidden(true)
                }
                if blockWidth >= 36 {
                    Text("\(segment.zoomLevel.formatted(.number.precision(.fractionLength(1))))×")
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                }
                if isSelected && differentiateWithoutColor && blockWidth >= 68 {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(isSelected ? .primary : .secondary)
            .padding(.horizontal, 10)
            .allowsHitTesting(false)

            HStack(spacing: 0) {
                resizeHandle(edge: .leading)
                Spacer(minLength: 0)
                resizeHandle(edge: .trailing)
            }
        }
        .frame(width: blockWidth, height: 28)
        .opacity(isGlobalZoomEnabled ? 1.0 : 0.42)
        .offset(x: leadingOffset)
        .contentShape(.rect(cornerRadius: 6))
        .onTapGesture {
            onSelect()
        }
        .gesture(
            DragGesture(minimumDistance: 3)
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
        )
        .contextMenu {
            Button("Center Focus", systemImage: "scope", action: onResetFocus)
            Divider()
            Button("Delete Zoom Segment", systemImage: "trash", role: .destructive, action: onDelete)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(sourceTitle), \(segment.zoomLevel.formatted(.number.precision(.fractionLength(1))))x, from \(RecordingTransportBarView.formatTimecode(segment.startTime)) to \(RecordingTransportBarView.formatTimecode(segment.endTime))"
        )
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, onSelect)
        .accessibilityAction(named: "Delete Zoom Segment", onDelete)
    }

    private var fillStyle: Color {
        if isSelected {
            Color.accentColor.opacity(0.32)
        } else {
            Color.accentColor.opacity(0.16)
        }
    }

    private enum Edge {
        case leading
        case trailing
    }

    private func resizeHandle(edge: Edge) -> some View {
        RoundedRectangle(cornerRadius: 2)
            .fill(isSelected ? Color.accentColor : Color.secondary.opacity(0.45))
            .frame(width: 4, height: 14)
            .padding(.horizontal, 3)
            .frame(width: 10, height: 28)
            .contentShape(.rect)
            .gesture(
                DragGesture(minimumDistance: 1)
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
