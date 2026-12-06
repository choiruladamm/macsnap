import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Resolved ScreenCaptureKit target and coordinate metadata for a single recording session.
struct RecordingSourceTarget {
    let mode: RecordingSourceMode
    let filter: SCContentFilter
    let sourceMetadata: RecordingEventLog.SourceMetadata
    /// Non-nil for area recordings: display-local CG points passed to `SCStreamConfiguration.sourceRect`.
    let streamSourceRect: CGRect?
    let videoWidth: Int
    let videoHeight: Int
    let scaleFactor: Double
    let primaryDisplayHeight: Double
    /// Global CG bounds of the source at start (full display, area rect, or initial window rect).
    let initialSourceFrameCG: CGRect
    /// Global CG bounds of the containing display.
    let displayBoundsCG: CGRect
    /// Global AppKit rect where the countdown overlay should center.
    let overlayAnchorRectAppKit: CGRect
    /// Non-nil for window recordings so live moves/resizes can be tracked.
    let trackedWindowID: CGWindowID?
    /// True when `filter` keeps MacSnap's own windows (recording controls, cards) out of the video.
    /// Window recordings capture one window only, so they always qualify.
    var excludesOwnApplication = true
    /// Exclusion preferences active when building the display capture filter (used for mid-recording refresh).
    var captureFilterOptions = RecordingCaptureFilterOptions()
}
