import Foundation

/// Decides when the zoomed timeline pages to keep the playhead in view.
///
/// A manual scroll (trackpad / wheel) suspends following so playback doesn't yank the view back.
/// Following resumes when playback starts, when the playhead jumps (seek, scrub, keyboard step while
/// paused), or once the playhead is back inside the viewport.
nonisolated struct RecordingTimelinePlayheadFollow: Equatable, Sendable {
    /// Playhead moves larger than this while playing count as a seek (a 30 Hz tick moves ~0.03 s at 1×).
    static let seekJumpSeconds = 0.5

    private(set) var isSuspended = false
    private var lastTime: Double?

    mutating func userDidScroll() {
        isSuspended = true
    }

    mutating func playbackDidStart() {
        isSuspended = false
    }

    /// New scroll offset for a playhead at `time`, or `nil` to leave the view where it is.
    mutating func offset(
        forPlayheadTime time: Double,
        isPlaying: Bool,
        totalDuration: Double,
        offset: Double,
        viewportWidth: Double,
        contentWidth: Double
    ) -> Double? {
        let previous = lastTime
        lastTime = time
        let playheadX = RecordingTimelineZoomGeometry.x(forTime: time, totalDuration: totalDuration, contentWidth: contentWidth)
        if isSuspended {
            let isSeek = !isPlaying || abs(time - (previous ?? time)) > Self.seekJumpSeconds
            let isVisible = playheadX >= offset && playheadX <= offset + viewportWidth
            guard isSeek || isVisible else { return nil }
            isSuspended = false
        }
        return RecordingTimelineZoomGeometry.followOffset(
            playheadX: playheadX,
            offset: offset,
            viewportWidth: viewportWidth,
            contentWidth: contentWidth
        )
    }
}
