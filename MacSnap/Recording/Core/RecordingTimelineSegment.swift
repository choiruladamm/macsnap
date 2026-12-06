import Foundation

/// One stretch of a paused-and-resumed take as it lands in the joined file.
nonisolated struct RecordingTimelineSegment: Equatable, Sendable {
    /// Host time of the segment's first written video frame.
    let startHostTime: Double
    /// Where that first frame sits in the joined file, taken from the join itself (so a segment with only
    /// audio, or video starting after the segment file's start, can't shift later segments).
    let fileOffset: Double
    /// Length of the segment's video. `nil` only for a final segment that was still recording at stop.
    let duration: Double?
}

/// Where a segment's video track landed in the joined file. `nil` placement = the segment had no video.
nonisolated struct JoinedSegmentPlacement: Equatable, Sendable {
    let videoStart: Double
    let videoDuration: Double
}
