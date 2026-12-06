import CoreGraphics
import Foundation

/// Pure layout and hit-testing geometry for zoom segment blocks along the timeline track.
///
/// Both `RecordingZoomSegmentBlockView` (block placement) and core tests share this single
/// source of truth so each block's visual rect, pointer hit area, and resize handles stay aligned.
nonisolated enum RecordingZoomTrackGeometry {
    static let minimumBlockWidth = 18.0
    static let blockHeight = 26.0
    static let maxResizeHandleWidth = 10.0
    static let zoomLabelMinWidth = 48.0
    static let iconAndZoomLabelMinWidth = 68.0
    static let selectionBadgeMinWidth = 88.0

    nonisolated enum SegmentLabelLayout: Equatable, Sendable {
        case none
        case iconOnly
        case zoomOnly
        case iconAndZoom
    }

    nonisolated struct BlockFrame: Equatable, Sendable {
        let segmentID: UUID
        let minX: Double
        let width: Double

        var maxX: Double {
            minX + width
        }

        func rect(inTrackHeight trackHeight: Double) -> CGRect {
            let y = max(0.0, (trackHeight - RecordingZoomTrackGeometry.blockHeight) * 0.5)
            return CGRect(x: minX, y: y, width: width, height: RecordingZoomTrackGeometry.blockHeight)
        }
    }

    nonisolated enum HitTarget: Equatable, Sendable {
        case body(UUID)
        case leadingResize(UUID)
        case trailingResize(UUID)

        var segmentID: UUID {
            switch self {
            case let .body(id), let .leadingResize(id), let .trailingResize(id):
                id
            }
        }
    }

    /// Computes a block's horizontal placement clamped within `0...trackWidth`.
    static func blockFrame(
        for segment: ZoomSegment,
        trackWidth: Double,
        totalDuration: Double
    ) -> BlockFrame {
        guard totalDuration.isFinite, totalDuration > 0,
              trackWidth.isFinite, trackWidth > 0 else {
            return BlockFrame(segmentID: segment.id, minX: 0, width: 0)
        }
        let segmentLength = max(0.0, segment.endTime - segment.startTime)
        let rawWidth = (segmentLength / totalDuration) * trackWidth
        let width = min(trackWidth, max(minimumBlockWidth, rawWidth))
        let rawMinX = (segment.startTime / totalDuration) * trackWidth
        let minX = min(max(0.0, rawMinX), max(0.0, trackWidth - width))
        return BlockFrame(segmentID: segment.id, minX: minX, width: width)
    }

    /// Computes each edge resize handle width so narrow blocks keep a draggable body in the middle.
    static func resizeHandleWidth(forBlockWidth blockWidth: Double) -> Double {
        guard blockWidth.isFinite, blockWidth > 0 else { return 0 }
        return min(maxResizeHandleWidth, blockWidth * 0.3)
    }

    /// Chooses a non-truncating label layout for a zoom block of width `blockWidth`.
    static func segmentLabelLayout(forBlockWidth blockWidth: Double) -> SegmentLabelLayout {
        guard blockWidth.isFinite else { return .none }
        if blockWidth >= iconAndZoomLabelMinWidth {
            return .iconAndZoom
        } else if blockWidth >= zoomLabelMinWidth {
            return .zoomOnly
        } else if blockWidth >= minimumBlockWidth {
            return .iconOnly
        } else {
            return .none
        }
    }

    /// Resolves which segment (and edge/body region) sits under horizontal position `x` on the track.
    ///
    /// Iterates in reverse order to match `ZStack` top-to-bottom hit-testing precedence.
    static func hitTest(
        x: Double,
        segments: [ZoomSegment],
        trackWidth: Double,
        totalDuration: Double
    ) -> HitTarget? {
        guard x.isFinite, trackWidth.isFinite, trackWidth > 0,
              totalDuration.isFinite, totalDuration > 0 else {
            return nil
        }

        for segment in segments.reversed() {
            let frame = blockFrame(for: segment, trackWidth: trackWidth, totalDuration: totalDuration)
            guard frame.width > 0, x >= frame.minX, x <= frame.maxX else { continue }
            let handleWidth = resizeHandleWidth(forBlockWidth: frame.width)
            if handleWidth > 0, x <= frame.minX + handleWidth {
                return .leadingResize(segment.id)
            }
            if handleWidth > 0, x >= frame.maxX - handleWidth {
                return .trailingResize(segment.id)
            }
            return .body(segment.id)
        }
        return nil
    }
}
