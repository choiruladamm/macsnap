import Foundation

/// Pure configuration parameters driving `ZoomPlanner` (Smart Zoom 2.0).
nonisolated struct ZoomPlannerConfig: Codable, Equatable, Sendable {
    static let defaultZoomLevel = 1.8
    static let minZoomLevel = 1.2
    static let maxZoomLevel = 3.0

    /// User-selected upper zoom bound for planned sessions.
    var zoomLevel: Double
    /// Minimum zoom level allowed when adaptive session framing backs off for spread-out actions.
    var minAdaptiveZoomLevel: Double
    /// Per-side normalized viewport margin kept around a session's bounding box.
    var adaptiveZoomMargin: Double
    var sensitivity: ZoomSensitivity
    /// Slight anticipation lead-in before a trigger event so the spring eases into the action.
    var leadInSeconds: Double
    /// How long to hold zoom after the last session activity before zooming back out.
    var idleZoomOutSeconds: Double
    /// Maximum gap between triggers grouped into one continuous zoom session.
    var sessionGapSeconds: Double
    /// Minimum unzoomed gap required between consecutive segments; shorter gaps are bridged to prevent pumping.
    var antiPumpMinGapSeconds: Double
    /// Normalized jump distance within a session that inserts a subtle ease-out pan waypoint.
    var bigJumpDistance: Double
    /// Temporary ease-out zoom multiplier applied during big cross-screen pans.
    var bigJumpZoomFactor: Double
    /// Minimum normalized shift between triggers to record a distinct focus keyframe.
    var keyframePanThreshold: Double
    /// Minimum segment duration kept to avoid rapid zoom flicker.
    var minSegmentDurationSeconds: Double
    /// Minimum number of key-down events required to start a standalone typing burst trigger.
    var typingBurstMinKeyCount: Int
    /// Maximum gap between consecutive key-down events belonging to the same typing burst.
    var typingBurstMaxGapSeconds: Double
    /// How far back to look for a recent click when locating the caret area for a typing burst.
    var typingCaretLookbackSeconds: Double
    /// Minimum low-speed hover time over a new spot required to emit a cursor dwell trigger.
    var dwellMinDurationSeconds: Double
    /// Minimum normalized travel from the prior anchor required before a new dwell can fire.
    var dwellMinTravelDistance: Double
    /// Maximum normalized drift radius around the dwell centroid while resting.
    var dwellRadius: Double
    /// Maximum smoothed normalized cursor speed (units/s) considered resting.
    var dwellMaxSpeed: Double
    /// Minimum peak approach speed (units/s) since the prior anchor to reject slow idle drift.
    var dwellMinApproachSpeed: Double
    /// Minimum normalized distance from a prior dwell or click to emit a distinct dwell trigger.
    var dwellDedupeDistance: Double
    /// Maximum gap between consecutive scroll events grouped into one scroll burst.
    var scrollBurstMaxGapSeconds: Double
    /// Minimum cumulative scroll delta magnitude (precise pixels, or non-precise ticks × 8) to trigger zoom.
    var scrollBurstMinMagnitude: Double
    /// Minimum normalized cursor displacement between `mouseDown` and `mouseUp` to emit a drag trigger.
    var dragMinDistance: Double

    static let `default` = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: defaultZoomLevel)

    static func forSensitivity(
        _ sensitivity: ZoomSensitivity,
        zoomLevel: Double = defaultZoomLevel
    ) -> ZoomPlannerConfig {
        let clampedZoom = min(max(zoomLevel, minZoomLevel), maxZoomLevel)
        switch sensitivity {
        case .low:
            return ZoomPlannerConfig(
                zoomLevel: clampedZoom,
                minAdaptiveZoomLevel: minZoomLevel,
                adaptiveZoomMargin: 0.15,
                sensitivity: .low,
                leadInSeconds: 0.12,
                idleZoomOutSeconds: 2.8,
                sessionGapSeconds: 3.8,
                antiPumpMinGapSeconds: 3.2,
                bigJumpDistance: 0.45,
                bigJumpZoomFactor: 0.82,
                keyframePanThreshold: 0.025,
                minSegmentDurationSeconds: 1.2,
                typingBurstMinKeyCount: 5,
                typingBurstMaxGapSeconds: 0.9,
                typingCaretLookbackSeconds: 15.0,
                dwellMinDurationSeconds: 0.60,
                dwellMinTravelDistance: 0.028,
                dwellRadius: 0.018,
                dwellMaxSpeed: 0.040,
                dwellMinApproachSpeed: 0.070,
                dwellDedupeDistance: 0.028,
                scrollBurstMaxGapSeconds: 0.45,
                scrollBurstMinMagnitude: 18.0,
                dragMinDistance: 0.035
            )
        case .medium:
            return ZoomPlannerConfig(
                zoomLevel: clampedZoom,
                minAdaptiveZoomLevel: minZoomLevel,
                adaptiveZoomMargin: 0.14,
                sensitivity: .medium,
                leadInSeconds: 0.12,
                idleZoomOutSeconds: 2.5,
                sessionGapSeconds: 3.2,
                antiPumpMinGapSeconds: 3.0,
                bigJumpDistance: 0.40,
                bigJumpZoomFactor: 0.82,
                keyframePanThreshold: 0.020,
                minSegmentDurationSeconds: 0.9,
                typingBurstMinKeyCount: 3,
                typingBurstMaxGapSeconds: 1.0,
                typingCaretLookbackSeconds: 15.0,
                dwellMinDurationSeconds: 0.45,
                dwellMinTravelDistance: 0.020,
                dwellRadius: 0.016,
                dwellMaxSpeed: 0.045,
                dwellMinApproachSpeed: 0.060,
                dwellDedupeDistance: 0.020,
                scrollBurstMaxGapSeconds: 0.45,
                scrollBurstMinMagnitude: 12.0,
                dragMinDistance: 0.030
            )
        case .high:
            return ZoomPlannerConfig(
                zoomLevel: clampedZoom,
                minAdaptiveZoomLevel: minZoomLevel,
                adaptiveZoomMargin: 0.12,
                sensitivity: .high,
                leadInSeconds: 0.10,
                idleZoomOutSeconds: 2.2,
                sessionGapSeconds: 2.6,
                antiPumpMinGapSeconds: 3.0,
                bigJumpDistance: 0.38,
                bigJumpZoomFactor: 0.85,
                keyframePanThreshold: 0.016,
                minSegmentDurationSeconds: 0.65,
                typingBurstMinKeyCount: 2,
                typingBurstMaxGapSeconds: 1.2,
                typingCaretLookbackSeconds: 15.0,
                dwellMinDurationSeconds: 0.35,
                dwellMinTravelDistance: 0.015,
                dwellRadius: 0.014,
                dwellMaxSpeed: 0.055,
                dwellMinApproachSpeed: 0.050,
                dwellDedupeDistance: 0.015,
                scrollBurstMaxGapSeconds: 0.45,
                scrollBurstMinMagnitude: 8.0,
                dragMinDistance: 0.025
            )
        }
    }
}
