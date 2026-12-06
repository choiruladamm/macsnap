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

    static let height = 26.0
    private static let cornerRadius = 6.0

    @State private var dragStartSegmentStart: Double?
    @State private var dragStartSegmentEnd: Double?
    @State private var isHovered = false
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

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Self.cornerRadius)
                .fill(fillStyle)
                .overlay {
                    RoundedRectangle(cornerRadius: Self.cornerRadius)
                        .strokeBorder(strokeStyle, lineWidth: isSelected ? 2 : 1)
                }

            HStack(spacing: 4) {
                if blockWidth >= 52 {
                    Image(systemName: segment.sourceSymbol)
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
            .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary.opacity(0.8)))
            .padding(.horizontal, 10)
            .allowsHitTesting(false)

            HStack(spacing: 0) {
                resizeHandle(edge: .leading)
                Spacer(minLength: 0)
                resizeHandle(edge: .trailing)
            }
        }
        .frame(width: blockWidth, height: Self.height)
        .opacity(isGlobalZoomEnabled ? 1.0 : 0.42)
        .offset(x: leadingOffset)
        .contentShape(.rect(cornerRadius: Self.cornerRadius))
        .onHover { isHovered = $0 }
        .onTapGesture {
            onSelect()
        }
        .gesture(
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
        )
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
    }

    private var fillStyle: Color {
        if isSelected {
            Color.accentColor
        } else if isHovered {
            Color.accentColor.opacity(0.32)
        } else {
            Color.accentColor.opacity(0.2)
        }
    }

    private var strokeStyle: Color {
        if isSelected {
            Color.accentColor.mix(with: .white, by: 0.35)
        } else {
            Color.accentColor.opacity(isHovered ? 0.8 : 0.5)
        }
    }

    private enum Edge {
        case leading
        case trailing
    }

    private func resizeHandle(edge: Edge) -> some View {
        Capsule()
            .fill(isSelected ? AnyShapeStyle(.white.opacity(0.9)) : AnyShapeStyle(Color.accentColor.opacity(0.7)))
            .frame(width: 3, height: 12)
            .opacity(isSelected || isHovered ? 1 : 0)
            .frame(width: 10, height: Self.height)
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
