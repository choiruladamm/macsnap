import CoreMedia
import Foundation

/// Aligns raw CoreMedia host-time timestamps to the encoded video timeline (`t == 0.0` at first video frame).
///
/// Both `SCStream` video/audio sample buffers (`CMSampleBufferGetPresentationTimeStamp`) and
/// `CMClockGetTime(CMClockGetHostTimeClock())` share the same monotonic host clock domain on macOS,
/// so subtracting the first video frame's PTS aligns input events to video frames without drift.
nonisolated struct RecordingTimelineClock: Equatable, Sendable {
    private(set) var anchorHostTime: Double?
    private(set) var fallbackStartHostTime: Double?
    private(set) var lastObservedVideoHostTime: Double?

    /// Returns the current host-clock timestamp in seconds (matching `CMSampleBuffer` presentation time domain).
    static func currentHostTimeSeconds() -> Double {
        CMClockGetTime(CMClockGetHostTimeClock()).seconds
    }

    /// Records the fallback start time (e.g. `recordingOutputDidStartRecording`) used if no video frame PTS is observed.
    mutating func setFallbackStart(hostTime: Double) {
        if fallbackStartHostTime == nil {
            fallbackStartHostTime = hostTime
        }
    }

    /// Anchors `t = 0` on the first valid video frame PTS and tracks the latest frame timestamp.
    mutating func recordVideoFrame(ptsSeconds: Double) {
        guard ptsSeconds.isFinite else { return }
        if anchorHostTime == nil {
            anchorHostTime = ptsSeconds
        }
        if let last = lastObservedVideoHostTime {
            lastObservedVideoHostTime = max(last, ptsSeconds)
        } else {
            lastObservedVideoHostTime = ptsSeconds
        }
    }

    var resolvedAnchorHostTime: Double? {
        anchorHostTime ?? fallbackStartHostTime
    }

    /// Converts a raw host-time timestamp to seconds on the video timeline.
    ///
    /// Returns `nil` when no anchor exists yet, or when `dropBeforeAnchor` is `true` and the event
    /// occurred strictly before `t = 0`.
    func videoTime(forHostTime hostTime: Double, dropBeforeAnchor: Bool = false) -> Double? {
        guard let anchor = resolvedAnchorHostTime, hostTime.isFinite else {
            return nil
        }
        let relative = hostTime - anchor
        if relative < 0 {
            return dropBeforeAnchor ? nil : 0
        }
        return relative
    }

    /// Resolves final video duration, preferring a valid positive encoded duration from `SCRecordingOutput` / `AVAsset`
    /// and falling back to elapsed host time between anchor and stop.
    func resolvedDuration(encodedDuration: Double?, stopHostTime: Double) -> Double {
        if let encodedDuration, encodedDuration.isFinite, encodedDuration > 0 {
            return encodedDuration
        }
        guard let anchor = resolvedAnchorHostTime, stopHostTime.isFinite else {
            return 0
        }
        let end = max(stopHostTime, lastObservedVideoHostTime ?? stopHostTime)
        return max(0, end - anchor)
    }
}
