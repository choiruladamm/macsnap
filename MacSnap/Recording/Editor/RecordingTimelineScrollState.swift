import Foundation

/// Live scroll metrics of the zoomable timeline. Deliberately not `@Observable`: scroll ticks and
/// playhead-follow checks read and write it without invalidating any view body.
final class RecordingTimelineScrollState {
    struct PinchAnchor {
        let time: Double
        let viewportX: Double
        let startZoom: Double
    }

    var offset = 0.0
    var viewportWidth = 0.0
    var pinchAnchor: PinchAnchor?
    var follow = RecordingTimelinePlayheadFollow()
}
