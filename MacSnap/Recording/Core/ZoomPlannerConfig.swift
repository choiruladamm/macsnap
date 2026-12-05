import Foundation

/// Pure configuration parameters driving `ZoomPlanner`.
nonisolated struct ZoomPlannerConfig: Codable, Equatable, Sendable {
    static let defaultZoomLevel = 1.8
    static let minZoomLevel = 1.2
    static let maxZoomLevel = 3.0

    var zoomLevel: Double
    var sensitivity: ZoomSensitivity
    /// Slight anticipation lead-in before a trigger event so the spring eases into the click.
    var leadInSeconds: Double
    /// How long to hold zoom after the last trigger event before zooming back out.
    var idleZoomOutSeconds: Double
    /// Maximum gap between triggers to consider merging into one continuous segment.
    var clusterMergeWindowSeconds: Double
    /// Maximum normalized distance between triggers to merge into the same zoom cluster.
    var clusterMergeDistance: Double
    /// Minimum segment duration kept to avoid rapid zoom flicker.
    var minSegmentDurationSeconds: Double
    /// Minimum number of key-down events required to start a standalone typing burst segment.
    var typingBurstMinKeyCount: Int
    /// Maximum gap between consecutive key-down events belonging to the same typing burst.
    var typingBurstMaxGapSeconds: Double
    /// How far back to look for a recent click when locating the caret area for a typing burst.
    var typingCaretLookbackSeconds: Double
    /// Whether single clicks trigger zoom (low sensitivity can require double-click or nearby follow-up, or stay click-triggered with longer merge/min duration).
    var minClicksToTrigger: Int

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
                sensitivity: .low,
                leadInSeconds: 0.12,
                idleZoomOutSeconds: 1.4,
                clusterMergeWindowSeconds: 2.5,
                clusterMergeDistance: 0.40,
                minSegmentDurationSeconds: 1.2,
                typingBurstMinKeyCount: 5,
                typingBurstMaxGapSeconds: 0.9,
                typingCaretLookbackSeconds: 15.0,
                minClicksToTrigger: 1
            )
        case .medium:
            return ZoomPlannerConfig(
                zoomLevel: clampedZoom,
                sensitivity: .medium,
                leadInSeconds: 0.12,
                idleZoomOutSeconds: 1.5,
                clusterMergeWindowSeconds: 2.0,
                clusterMergeDistance: 0.35,
                minSegmentDurationSeconds: 0.9,
                typingBurstMinKeyCount: 3,
                typingBurstMaxGapSeconds: 1.0,
                typingCaretLookbackSeconds: 15.0,
                minClicksToTrigger: 1
            )
        case .high:
            return ZoomPlannerConfig(
                zoomLevel: clampedZoom,
                sensitivity: .high,
                leadInSeconds: 0.10,
                idleZoomOutSeconds: 1.6,
                clusterMergeWindowSeconds: 1.5,
                clusterMergeDistance: 0.28,
                minSegmentDurationSeconds: 0.65,
                typingBurstMinKeyCount: 2,
                typingBurstMaxGapSeconds: 1.2,
                typingCaretLookbackSeconds: 15.0,
                minClicksToTrigger: 1
            )
        }
    }
}
