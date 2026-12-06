import Foundation

/// A timed focal target inside a `ZoomSegment`, allowing a single zoom session to pan
/// smoothly across multiple points of interest without zooming out between them.
nonisolated struct ZoomFocusKeyframe: Codable, Equatable, Hashable, Sendable {
    var time: Double
    var focus: ZoomFocusPoint
    /// Optional relative zoom multiplier in `(0, 1]` applied to the enclosing segment's `zoomLevel`
    /// (for per-keyframe sliding-window adaptive backoff or temporary ease-out during a large pan).
    /// When `nil`, the enclosing segment's full `zoomLevel` applies (`factor == 1.0`).
    var zoomFactor: Double?
    /// Marks an intermediate big-jump ease-out transition waypoint where dead-zone follow pauses.
    var isPanEaseOut: Bool

    private enum CodingKeys: String, CodingKey {
        case time
        case focus
        case zoomFactor
        case isPanEaseOut
    }

    init(
        time: Double,
        focus: ZoomFocusPoint,
        zoomFactor: Double? = nil,
        isPanEaseOut: Bool = false
    ) {
        self.time = time
        self.focus = focus
        if let zoomFactor, zoomFactor.isFinite {
            let clamped = min(max(zoomFactor, 0.1), 1.0)
            self.zoomFactor = clamped < 1.0 - 1e-9 ? clamped : nil
        } else {
            self.zoomFactor = nil
        }
        self.isPanEaseOut = isPanEaseOut
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let time = try container.decode(Double.self, forKey: .time)
        let focus = try container.decode(ZoomFocusPoint.self, forKey: .focus)
        let zoomFactor = try container.decodeIfPresent(Double.self, forKey: .zoomFactor)
        let isPanEaseOut = try container.decodeIfPresent(Bool.self, forKey: .isPanEaseOut) ?? false
        self.init(time: time, focus: focus, zoomFactor: zoomFactor, isPanEaseOut: isPanEaseOut)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(time, forKey: .time)
        try container.encode(focus, forKey: .focus)
        if let zoomFactor {
            try container.encode(zoomFactor, forKey: .zoomFactor)
        }
        if isPanEaseOut {
            try container.encode(true, forKey: .isPanEaseOut)
        }
    }
}
