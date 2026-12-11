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
    let shortcutTimeline: ShortcutOverlayTimeline
    let showKeyboardShortcuts: Bool
    /// Output aspect reframing applied on top of the zoom camera; `nil` keeps the source framing.
    let aspect: RecordingExportAspect?
    /// Baked reframe crop path following the zoom-plan focus; built only when `aspect` is set.
    let reframeTimeline: RecordingReframeTimeline?

    /// Resolves the output frame rate for a render plan.
    ///
    /// Priority:
    /// 1. Explicit `overrideFrameRate` (GIF export fps, or an export preset's `config.frameRate`).
    /// 2. Event log `video.targetFrameRate` (e.g. 60 fps) — preferred over `trackFrameRate` because
    ///    ScreenCaptureKit produces variable-frame-rate masters whose `nominalFrameRate` drops low
    ///    on mostly static screens.
    /// 3. Track `nominalFrameRate` when no event log is present.
    /// 4. Fallback `60.0` fps.
    static func resolveFrameRate(
        overrideFrameRate: Double? = nil,
        eventLog: RecordingEventLog?,
        trackFrameRate: Double
    ) -> Double {
        if let overrideFrameRate, overrideFrameRate.isFinite, overrideFrameRate > 1.0 {
            return overrideFrameRate
        }
        if let targetFrameRate = eventLog?.video.targetFrameRate, targetFrameRate > 1 {
            return Double(targetFrameRate)
        }
        if trackFrameRate.isFinite, trackFrameRate > 1.0 {
            return trackFrameRate
        }
        return 60.0
    }

    /// Builds a render plan from an F8a event log and export configuration.
    ///
    /// Pass explicit `overrideSegments` (for F8c manual timeline edits) to bypass `ZoomPlanner`.
    /// Callers doing interactive live preview edits may pass pre-baked sub-timelines whose inputs
    /// have not changed to avoid redundant O(duration) re-baking on the main actor.
    static func make(
        eventLog: RecordingEventLog?,
        overrideSegments: [ZoomSegment]? = nil,
        overrideOutputSize: CGSize? = nil,
        overrideFrameRate: Double? = nil,
        sourceSize: CGSize,
        duration: Double,
        frameRate: Double,
        config: RecordingExportConfig,
        outcomes: [ZoomActionOutcome] = [],
        cachedCameraTimeline: ZoomCameraTimeline? = nil,
        cachedCursorTimeline: CursorTimeline? = nil,
        cachedShortcutTimeline: ShortcutOverlayTimeline? = nil
    ) -> RecordingRenderPlan {
        let safeDuration = max(duration, eventLog?.video.duration ?? 0.0)
        let safeFrameRate = resolveFrameRate(
            overrideFrameRate: overrideFrameRate ?? config.resolvedFrameRateOverride,
            eventLog: eventLog,
            trackFrameRate: frameRate
        )
        let outputSize = overrideOutputSize ?? config.resolvedOutputSize(for: sourceSize)

        let plannedSegments: [ZoomSegment]
        if let overrideSegments {
            plannedSegments = overrideSegments
        } else if config.autoZoomEnabled, let eventLog {
            plannedSegments = ZoomPlanner.plan(log: eventLog, config: config.plannerConfig, outcomes: outcomes)
        } else {
            plannedSegments = []
        }

        let activeSegments = config.autoZoomEnabled ? plannedSegments : []
        let cursorSamples = eventLog?.cursorSamples ?? []
        let events = eventLog?.events ?? []

        let cameraTimeline = cachedCameraTimeline ?? ZoomCameraTimeline(
            duration: safeDuration,
            videoSize: sourceSize,
            segments: activeSegments,
            cursorSamples: cursorSamples
        )
        let cursorTimeline = cachedCursorTimeline ?? CursorTimeline(
            duration: safeDuration,
            videoSize: sourceSize,
            cursorSamples: cursorSamples,
            events: events,
            style: config.cursorStyle
        )

        let shortcutTimeline = cachedShortcutTimeline ?? ShortcutOverlayTimeline(events: eventLog?.shortcutEvents ?? [])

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
            frameStyle: config.frameStyle,
            shortcutTimeline: shortcutTimeline,
            showKeyboardShortcuts: config.showKeyboardShortcuts && !shortcutTimeline.isEmpty,
            aspect: config.aspect,
            reframeTimeline: config.aspect.map {
                RecordingReframeTimeline(
                    duration: safeDuration,
                    segments: activeSegments,
                    cameraTimeline: config.autoZoomEnabled ? cameraTimeline : nil,
                    sourceSize: sourceSize,
                    aspect: $0
                )
            }
        )
    }
}
