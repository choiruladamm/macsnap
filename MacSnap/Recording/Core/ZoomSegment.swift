import Foundation

/// A single auto-generated or user-edited zoom span on the video timeline.
///
/// Designed as a stable, `Codable` model shared by F8b auto-zoom planning and F8c timeline editing.
nonisolated struct ZoomSegment: Codable, Equatable, Identifiable, Sendable {
    nonisolated enum Source: String, Codable, Equatable, Sendable {
        case click
        case typing
        case manual
    }

    let id: UUID
    var startTime: Double
    var endTime: Double
    var zoomLevel: Double
    var focus: ZoomFocusPoint
    var source: Source

    init(
        id: UUID = UUID(),
        startTime: Double,
        endTime: Double,
        zoomLevel: Double,
        focus: ZoomFocusPoint,
        source: Source = .click
    ) {
        self.id = id
        self.startTime = startTime
        self.endTime = max(startTime, endTime)
        self.zoomLevel = max(1.0, zoomLevel)
        self.focus = focus
        self.source = source
    }

    var duration: Double {
        max(0.0, endTime - startTime)
    }

    func contains(time: Double) -> Bool {
        time >= startTime && time <= endTime
    }
}
