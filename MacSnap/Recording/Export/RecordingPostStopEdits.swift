import Foundation

/// Timeline edits from a recording's saved edit project that the post-stop card exports with.
nonisolated struct RecordingPostStopEdits: Equatable, Sendable {
    /// Edited zoom segments, or `nil` to plan zoom from the event log.
    var segments: [ZoomSegment]?
    /// Saved trim, or `nil` for the full recording.
    var trimRange: RecordingTrimRange?
}
