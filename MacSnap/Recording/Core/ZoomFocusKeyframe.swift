import Foundation

/// A timed focal target inside a `ZoomSegment`, allowing a single zoom session to pan
/// smoothly across multiple points of interest without zooming out between them.
nonisolated struct ZoomFocusKeyframe: Codable, Equatable, Hashable, Sendable {
    var time: Double
    var focus: ZoomFocusPoint
    /// Optional per-keyframe zoom override (e.g., slight temporary ease-out during a large pan).
    /// When `nil`, the enclosing segment's `zoomLevel` applies.
    var zoomLevel: Double?

    init(
        time: Double,
        focus: ZoomFocusPoint,
        zoomLevel: Double? = nil
    ) {
        self.time = time
        self.focus = focus
        self.zoomLevel = zoomLevel
    }
}
