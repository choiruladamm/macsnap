import Foundation

/// Pure configuration parameters driving `ZoomPlanner`.
nonisolated struct ZoomPlannerConfig: Codable, Equatable, Sendable {
    static let defaultZoomLevel = 1.8
    static let minZoomLevel = 1.2
    static let maxZoomLevel = 3.0
    static let defaultMinAdaptiveZoomLevel = 1.25

    /// High-level zoom planning mode (`follow` cursor or `clicks` only).
    var style: ZoomStyle
    /// User-selected upper zoom bound for planned sessions.
    var zoomLevel: Double
    /// Minimum zoom level allowed when adaptive per-keyframe framing backs off for spread-out actions.
    var minAdaptiveZoomLevel: Double
    /// Per-side normalized viewport margin kept around local action bounding boxes.
    var adaptiveZoomMargin: Double
    /// Half-width (seconds) of the sliding window (`±adaptiveZoomWindowSeconds`) used for per-keyframe adaptive zoom.
    var adaptiveZoomWindowSeconds: Double
    var sensitivity: ZoomSensitivity
    /// Slight anticipation lead-in before a trigger event so the spring eases into the action.
    var leadInSeconds: Double
    /// How long to hold zoom after explicit activity (clicks, drags, scrolls, typing) before zooming out.
    var idleZoomOutSeconds: Double
    /// How long a hover dwell trigger extends a session before zooming out.
    var dwellIdleZoomOutSeconds: Double
    /// Maximum gap between triggers grouped into one continuous zoom session.
    var sessionGapSeconds: Double
    /// Minimum unzoomed gap required between consecutive segments; shorter gaps within the same viewport are bridged.
    var antiPumpMinGapSeconds: Double
    /// Soft duration cap (seconds) on a single zoom session unless explicit clicks/typing within the viewport keep it alive.
    var maxSessionDurationSeconds: Double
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
    /// Minimum peak approach speed (units/s) to initiate a dwell sequence and reject slow idle drift.
    var dwellMinApproachSpeed: Double
    /// Minimum normalized distance from a prior dwell or click to emit a distinct dwell trigger.
    var dwellDedupeDistance: Double
    /// Maximum gap (seconds) between consecutive dwells forming a local scanning pattern.
    var dwellScanMaxGapSeconds: Double
    /// Maximum normalized step distance between consecutive dwells forming a local scanning pattern.
    var dwellScanMaxStepDistance: Double
    /// Maximum gap between consecutive scroll events grouped into one scroll burst.
    var scrollBurstMaxGapSeconds: Double
    /// Minimum cumulative scroll delta magnitude (precise pixels, or non-precise ticks × 8) to trigger zoom.
    var scrollBurstMinMagnitude: Double
    /// Minimum normalized cursor displacement between `mouseDown` and `mouseUp` to emit a drag trigger.
    var dragMinDistance: Double

    private enum CodingKeys: String, CodingKey {
        case style
        case zoomLevel
        case minAdaptiveZoomLevel
        case adaptiveZoomMargin
        case adaptiveZoomWindowSeconds
        case sensitivity
        case leadInSeconds
        case idleZoomOutSeconds
        case dwellIdleZoomOutSeconds
        case sessionGapSeconds
        case antiPumpMinGapSeconds
        case maxSessionDurationSeconds
        case bigJumpDistance
        case bigJumpZoomFactor
        case keyframePanThreshold
        case minSegmentDurationSeconds
        case typingBurstMinKeyCount
        case typingBurstMaxGapSeconds
        case typingCaretLookbackSeconds
        case dwellMinDurationSeconds
        case dwellMinTravelDistance
        case dwellRadius
        case dwellMaxSpeed
        case dwellMinApproachSpeed
        case dwellDedupeDistance
        case dwellScanMaxGapSeconds
        case dwellScanMaxStepDistance
        case scrollBurstMaxGapSeconds
        case scrollBurstMinMagnitude
        case dragMinDistance
    }

    init(
        style: ZoomStyle = .follow,
        zoomLevel: Double,
        minAdaptiveZoomLevel: Double,
        adaptiveZoomMargin: Double,
        adaptiveZoomWindowSeconds: Double,
        sensitivity: ZoomSensitivity,
        leadInSeconds: Double,
        idleZoomOutSeconds: Double,
        dwellIdleZoomOutSeconds: Double,
        sessionGapSeconds: Double,
        antiPumpMinGapSeconds: Double,
        maxSessionDurationSeconds: Double,
        bigJumpDistance: Double,
        bigJumpZoomFactor: Double,
        keyframePanThreshold: Double,
        minSegmentDurationSeconds: Double,
        typingBurstMinKeyCount: Int,
        typingBurstMaxGapSeconds: Double,
        typingCaretLookbackSeconds: Double,
        dwellMinDurationSeconds: Double,
        dwellMinTravelDistance: Double,
        dwellRadius: Double,
        dwellMaxSpeed: Double,
        dwellMinApproachSpeed: Double,
        dwellDedupeDistance: Double,
        dwellScanMaxGapSeconds: Double,
        dwellScanMaxStepDistance: Double,
        scrollBurstMaxGapSeconds: Double,
        scrollBurstMinMagnitude: Double,
        dragMinDistance: Double
    ) {
        self.style = style
        self.zoomLevel = zoomLevel
        self.minAdaptiveZoomLevel = minAdaptiveZoomLevel
        self.adaptiveZoomMargin = adaptiveZoomMargin
        self.adaptiveZoomWindowSeconds = adaptiveZoomWindowSeconds
        self.sensitivity = sensitivity
        self.leadInSeconds = leadInSeconds
        self.idleZoomOutSeconds = idleZoomOutSeconds
        self.dwellIdleZoomOutSeconds = dwellIdleZoomOutSeconds
        self.sessionGapSeconds = sessionGapSeconds
        self.antiPumpMinGapSeconds = antiPumpMinGapSeconds
        self.maxSessionDurationSeconds = maxSessionDurationSeconds
        self.bigJumpDistance = bigJumpDistance
        self.bigJumpZoomFactor = bigJumpZoomFactor
        self.keyframePanThreshold = keyframePanThreshold
        self.minSegmentDurationSeconds = minSegmentDurationSeconds
        self.typingBurstMinKeyCount = typingBurstMinKeyCount
        self.typingBurstMaxGapSeconds = typingBurstMaxGapSeconds
        self.typingCaretLookbackSeconds = typingCaretLookbackSeconds
        self.dwellMinDurationSeconds = dwellMinDurationSeconds
        self.dwellMinTravelDistance = dwellMinTravelDistance
        self.dwellRadius = dwellRadius
        self.dwellMaxSpeed = dwellMaxSpeed
        self.dwellMinApproachSpeed = dwellMinApproachSpeed
        self.dwellDedupeDistance = dwellDedupeDistance
        self.dwellScanMaxGapSeconds = dwellScanMaxGapSeconds
        self.dwellScanMaxStepDistance = dwellScanMaxStepDistance
        self.scrollBurstMaxGapSeconds = scrollBurstMaxGapSeconds
        self.scrollBurstMinMagnitude = scrollBurstMinMagnitude
        self.dragMinDistance = dragMinDistance
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.style = try container.decodeIfPresent(ZoomStyle.self, forKey: .style) ?? .follow
        self.zoomLevel = try container.decode(Double.self, forKey: .zoomLevel)
        self.minAdaptiveZoomLevel = try container.decode(Double.self, forKey: .minAdaptiveZoomLevel)
        self.adaptiveZoomMargin = try container.decode(Double.self, forKey: .adaptiveZoomMargin)
        self.adaptiveZoomWindowSeconds = try container.decode(Double.self, forKey: .adaptiveZoomWindowSeconds)
        self.sensitivity = try container.decode(ZoomSensitivity.self, forKey: .sensitivity)
        self.leadInSeconds = try container.decode(Double.self, forKey: .leadInSeconds)
        self.idleZoomOutSeconds = try container.decode(Double.self, forKey: .idleZoomOutSeconds)
        self.dwellIdleZoomOutSeconds = try container.decode(Double.self, forKey: .dwellIdleZoomOutSeconds)
        self.sessionGapSeconds = try container.decode(Double.self, forKey: .sessionGapSeconds)
        self.antiPumpMinGapSeconds = try container.decode(Double.self, forKey: .antiPumpMinGapSeconds)
        self.maxSessionDurationSeconds = try container.decode(Double.self, forKey: .maxSessionDurationSeconds)
        self.bigJumpDistance = try container.decode(Double.self, forKey: .bigJumpDistance)
        self.bigJumpZoomFactor = try container.decode(Double.self, forKey: .bigJumpZoomFactor)
        self.keyframePanThreshold = try container.decode(Double.self, forKey: .keyframePanThreshold)
        self.minSegmentDurationSeconds = try container.decode(Double.self, forKey: .minSegmentDurationSeconds)
        self.typingBurstMinKeyCount = try container.decode(Int.self, forKey: .typingBurstMinKeyCount)
        self.typingBurstMaxGapSeconds = try container.decode(Double.self, forKey: .typingBurstMaxGapSeconds)
        self.typingCaretLookbackSeconds = try container.decode(Double.self, forKey: .typingCaretLookbackSeconds)
        self.dwellMinDurationSeconds = try container.decode(Double.self, forKey: .dwellMinDurationSeconds)
        self.dwellMinTravelDistance = try container.decode(Double.self, forKey: .dwellMinTravelDistance)
        self.dwellRadius = try container.decode(Double.self, forKey: .dwellRadius)
        self.dwellMaxSpeed = try container.decode(Double.self, forKey: .dwellMaxSpeed)
        self.dwellMinApproachSpeed = try container.decode(Double.self, forKey: .dwellMinApproachSpeed)
        self.dwellDedupeDistance = try container.decode(Double.self, forKey: .dwellDedupeDistance)
        self.dwellScanMaxGapSeconds = try container.decode(Double.self, forKey: .dwellScanMaxGapSeconds)
        self.dwellScanMaxStepDistance = try container.decode(Double.self, forKey: .dwellScanMaxStepDistance)
        self.scrollBurstMaxGapSeconds = try container.decode(Double.self, forKey: .scrollBurstMaxGapSeconds)
        self.scrollBurstMinMagnitude = try container.decode(Double.self, forKey: .scrollBurstMinMagnitude)
        self.dragMinDistance = try container.decode(Double.self, forKey: .dragMinDistance)
    }

    static let `default` = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: defaultZoomLevel, style: .follow)

    static func forSensitivity(
        _ sensitivity: ZoomSensitivity,
        zoomLevel: Double = defaultZoomLevel,
        style: ZoomStyle = .follow
    ) -> ZoomPlannerConfig {
        let clampedZoom = min(max(zoomLevel, minZoomLevel), maxZoomLevel)
        let adaptiveFloor = min(defaultMinAdaptiveZoomLevel, clampedZoom)
        // Sensitivity is a Clicks only setting (the picker is hidden for Follow), so Follow always uses medium.
        switch style == .follow ? .medium : sensitivity {
        case .low:
            return ZoomPlannerConfig(
                style: style,
                zoomLevel: clampedZoom,
                minAdaptiveZoomLevel: adaptiveFloor,
                adaptiveZoomMargin: 0.15,
                adaptiveZoomWindowSeconds: 2.0,
                sensitivity: .low,
                leadInSeconds: 0.18,
                idleZoomOutSeconds: 2.1,
                dwellIdleZoomOutSeconds: 1.2,
                sessionGapSeconds: 3.1,
                antiPumpMinGapSeconds: 1.9,
                maxSessionDurationSeconds: 18.0,
                bigJumpDistance: 0.45,
                bigJumpZoomFactor: 0.82,
                keyframePanThreshold: 0.025,
                minSegmentDurationSeconds: 1.2,
                typingBurstMinKeyCount: 5,
                typingBurstMaxGapSeconds: 0.9,
                typingCaretLookbackSeconds: 15.0,
                dwellMinDurationSeconds: 0.72,
                dwellMinTravelDistance: 0.032,
                dwellRadius: 0.018,
                dwellMaxSpeed: 0.040,
                dwellMinApproachSpeed: 0.30,
                dwellDedupeDistance: 0.032,
                dwellScanMaxGapSeconds: 1.8,
                dwellScanMaxStepDistance: 0.18,
                scrollBurstMaxGapSeconds: 0.45,
                scrollBurstMinMagnitude: 18.0,
                dragMinDistance: 0.035
            )
        case .medium:
            return ZoomPlannerConfig(
                style: style,
                zoomLevel: clampedZoom,
                minAdaptiveZoomLevel: adaptiveFloor,
                adaptiveZoomMargin: 0.14,
                adaptiveZoomWindowSeconds: 2.0,
                sensitivity: .medium,
                leadInSeconds: 0.18,
                idleZoomOutSeconds: 1.8,
                dwellIdleZoomOutSeconds: 1.0,
                sessionGapSeconds: 3.0,
                antiPumpMinGapSeconds: 1.6,
                maxSessionDurationSeconds: 15.0,
                bigJumpDistance: 0.40,
                bigJumpZoomFactor: 0.82,
                keyframePanThreshold: 0.020,
                minSegmentDurationSeconds: 0.9,
                typingBurstMinKeyCount: 3,
                typingBurstMaxGapSeconds: 1.0,
                typingCaretLookbackSeconds: 15.0,
                dwellMinDurationSeconds: 0.60,
                dwellMinTravelDistance: 0.028,
                dwellRadius: 0.016,
                dwellMaxSpeed: 0.045,
                dwellMinApproachSpeed: 0.25,
                dwellDedupeDistance: 0.028,
                dwellScanMaxGapSeconds: 2.0,
                dwellScanMaxStepDistance: 0.22,
                scrollBurstMaxGapSeconds: 0.45,
                scrollBurstMinMagnitude: 12.0,
                dragMinDistance: 0.030
            )
        case .high:
            return ZoomPlannerConfig(
                style: style,
                zoomLevel: clampedZoom,
                minAdaptiveZoomLevel: adaptiveFloor,
                adaptiveZoomMargin: 0.12,
                adaptiveZoomWindowSeconds: 2.0,
                sensitivity: .high,
                leadInSeconds: 0.16,
                idleZoomOutSeconds: 1.5,
                dwellIdleZoomOutSeconds: 0.8,
                sessionGapSeconds: 3.0,
                antiPumpMinGapSeconds: 1.3,
                maxSessionDurationSeconds: 12.0,
                bigJumpDistance: 0.38,
                bigJumpZoomFactor: 0.85,
                keyframePanThreshold: 0.016,
                minSegmentDurationSeconds: 0.65,
                typingBurstMinKeyCount: 2,
                typingBurstMaxGapSeconds: 1.2,
                typingCaretLookbackSeconds: 15.0,
                dwellMinDurationSeconds: 0.48,
                dwellMinTravelDistance: 0.024,
                dwellRadius: 0.014,
                dwellMaxSpeed: 0.055,
                dwellMinApproachSpeed: 0.20,
                dwellDedupeDistance: 0.024,
                dwellScanMaxGapSeconds: 2.2,
                dwellScanMaxStepDistance: 0.26,
                scrollBurstMaxGapSeconds: 0.45,
                scrollBurstMinMagnitude: 8.0,
                dragMinDistance: 0.025
            )
        }
    }
}
