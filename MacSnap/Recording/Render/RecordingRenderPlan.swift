import CoreGraphics
import Foundation

/// Immutable, thread-safe snapshot of everything needed to render frames for both offline export
/// and F8c live preview (`AVPlayerItem.videoComposition`).
nonisolated struct RecordingRenderPlan: Sendable {
    let sourceSize: CGSize
    let outputSize: CGSize
    let frameRate: Double
    let duration: Double
    let autoZoomEnabled: Bool
    let segments: [ZoomSegment]
    let cameraTimeline: ZoomCameraTimeline
    let cursorTimeline: CursorTimeline
    let cursorStyle: RecordingCursorStyle
    let frameStyle: RecordingFrameStyle

    /// Builds a render plan from an F8a event log and export configuration.
    ///
    /// Pass explicit `overrideSegments` (for F8c manual timeline edits) to bypass `ZoomPlanner`.
    static func make(
        eventLog: RecordingEventLog?,
        overrideSegments: [ZoomSegment]? = nil,
        overrideOutputSize: CGSize? = nil,
        sourceSize: CGSize,
        duration: Double,
        frameRate: Double,
        config: RecordingExportConfig
    ) -> RecordingRenderPlan {
        let safeDuration = max(duration, eventLog?.video.duration ?? 0.0)
        let safeFrameRate = frameRate > 1.0 ? frameRate : Double(eventLog?.video.targetFrameRate ?? 60)
        let outputSize = overrideOutputSize ?? config.resolvedOutputSize(for: sourceSize)

        let plannedSegments: [ZoomSegment]
        if let overrideSegments {
            plannedSegments = overrideSegments
        } else if config.autoZoomEnabled, let eventLog {
            plannedSegments = ZoomPlanner.plan(log: eventLog, config: config.plannerConfig)
        } else {
            plannedSegments = []
        }

        let activeSegments = config.autoZoomEnabled ? plannedSegments : []
        let cursorSamples = eventLog?.cursorSamples ?? []
        let events = eventLog?.events ?? []

        let cameraTimeline = ZoomCameraTimeline(
            duration: safeDuration,
            videoSize: sourceSize,
            segments: activeSegments,
            cursorSamples: cursorSamples
        )
        let cursorTimeline = CursorTimeline(
            duration: safeDuration,
            videoSize: sourceSize,
            cursorSamples: cursorSamples,
            events: events,
            style: config.cursorStyle
        )

        return RecordingRenderPlan(
            sourceSize: sourceSize,
            outputSize: outputSize,
            frameRate: safeFrameRate,
            duration: safeDuration,
            autoZoomEnabled: config.autoZoomEnabled,
            segments: plannedSegments,
            cameraTimeline: cameraTimeline,
            cursorTimeline: cursorTimeline,
            cursorStyle: config.cursorStyle,
            frameStyle: config.frameStyle
        )
    }
}
