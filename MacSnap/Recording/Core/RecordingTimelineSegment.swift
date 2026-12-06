import Foundation

/// One stretch of a paused-and-resumed take as it lands in the joined file.
nonisolated struct RecordingTimelineSegment: Equatable, Sendable {
    /// Host time of the segment's first written video frame (file time 0 of that segment).
    let startHostTime: Double
    /// Encoded length of the segment file. `nil` for the final segment, which runs until stop.
    let duration: Double?
}
