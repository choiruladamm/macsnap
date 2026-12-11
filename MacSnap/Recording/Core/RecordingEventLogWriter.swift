import CoreGraphics
import Foundation

/// Accumulates raw host-time pointer samples, input events, and geometry updates during a recording,
/// then normalizes timestamps onto the video timeline and writes `<name>.events.json` atomically.
nonisolated final class RecordingEventLogWriter {
    struct RawCursorSample: Equatable, Sendable {
        let hostTime: Double
        let x: Double
        let y: Double
        let inside: Bool
    }

    enum RawInputEvent: Equatable, Sendable {
        case mouseDown(hostTime: Double, x: Double, y: Double, button: RecordingEventLog.MouseButton, clickCount: Int, inside: Bool)
        case mouseUp(hostTime: Double, x: Double, y: Double, button: RecordingEventLog.MouseButton, inside: Bool)
        case scroll(hostTime: Double, x: Double, y: Double, deltaX: Double, deltaY: Double, isPrecise: Bool, inside: Bool)
        case keyDown(hostTime: Double)

        var hostTime: Double {
            switch self {
            case let .mouseDown(hostTime, _, _, _, _, _),
                 let .mouseUp(hostTime, _, _, _, _),
                 let .scroll(hostTime, _, _, _, _, _, _),
                 let .keyDown(hostTime):
                hostTime
            }
        }
    }

    struct RawGeometrySnapshot: Equatable, Sendable {
        let hostTime: Double
        let sourceRect: RecordingEventLog.EventRect
        let displayBounds: RecordingEventLog.EventRect
        let scaleFactor: Double
    }

    struct RawShortcutEvent: Equatable, Sendable {
        let hostTime: Double
        let display: String
    }

    private(set) var clock = RecordingTimelineClock()
    private var rawCursorSamples: [RawCursorSample] = []
    private var rawEvents: [RawInputEvent] = []
    private var rawGeometryUpdates: [RawGeometrySnapshot] = []
    private var rawShortcutEvents: [RawShortcutEvent] = []
    /// #130: video-pixel frames keyed by host time (element under a click, caret while typing).
    private var rawElementFrames: [(hostTime: Double, frame: RecordingEventLog.EventRect, role: RecordingEventLog.ElementRole)] = []
    private var rawCaretBounds: [(hostTime: Double, frame: RecordingEventLog.EventRect)] = []
    var accessibilityTiming: RecordingEventLog.AccessibilityTiming?
    /// Host-time spans where writing was paused. Fallback mapping for sessions that can't report segments:
    /// samples inside are dropped and everything after is shifted back by the paused time.
    private(set) var pauses: [ClosedRange<Double>] = []
    /// Exact mapping for a paused take, from the session: where each joined segment starts in host time
    /// and how long it is in the file. Overrides `pauses` when set.
    private(set) var segments: [RecordingTimelineSegment] = []

    /// Minimum tolerance before frame 0 so clicks that coincide with the exact start instant are clamped to 0.0
    /// while stale pre-start events are dropped.
    private static let preStartClampWindowSeconds = 0.05

    func setFallbackStart(hostTime: Double) {
        clock.setFallbackStart(hostTime: hostTime)
    }

    func recordVideoFrame(ptsSeconds: Double) {
        clock.recordVideoFrame(ptsSeconds: ptsSeconds)
    }

    /// Marks `start...end` (host time) as paused: removed from the video timeline.
    func recordPause(fromHostTime start: Double, toHostTime end: Double) {
        guard start.isFinite, end.isFinite, end > start else { return }
        pauses.append(start...end)
    }

    /// Segments must be in recording order. Empty segments (no frames) are ignored.
    func setSegments(_ segments: [RecordingTimelineSegment]) {
        self.segments = segments
    }

    var totalPausedSeconds: Double {
        pauses.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
    }

    /// Maps host time to seconds in the joined file using each segment's `fileOffset`. Time outside every
    /// segment (the static tail before a pause, the pause itself, the wait for the first frame after
    /// resume, and anything after a take that ended paused) is not in the file: `nil`, or the nearest
    /// content point when `clampBetweenSegments` is set.
    func segmentVideoTime(forHostTime hostTime: Double, clampBetweenSegments: Bool = false) -> Double? {
        for (index, segment) in segments.enumerated() {
            if hostTime < segment.startHostTime {
                if index == 0 {
                    let lead = hostTime - segment.startHostTime
                    if lead >= -Self.preStartClampWindowSeconds {
                        return segment.fileOffset
                    }
                    return (clampBetweenSegments && segment.fileOffset > 0) ? segment.fileOffset : nil
                }
                return clampBetweenSegments ? segment.fileOffset : nil
            }
            let local = hostTime - segment.startHostTime
            guard let duration = segment.duration else {
                return segment.fileOffset + local
            }
            if local <= duration {
                return segment.fileOffset + local
            }
        }
        guard clampBetweenSegments, let last = segments.last else { return nil }
        return last.fileOffset + (last.duration ?? 0)
    }

    /// Maps host time onto the gapless output timeline. Inside a pause returns `nil`, or the resume
    /// point when `clampInsidePause` is set (state like geometry still applies after resuming).
    func unpausedHostTime(_ hostTime: Double, clampInsidePause: Bool = false) -> Double? {
        var shift = 0.0
        for pause in pauses {
            if hostTime >= pause.upperBound {
                shift += pause.upperBound - pause.lowerBound
            } else if hostTime >= pause.lowerBound {
                guard clampInsidePause else { return nil }
                return pause.lowerBound - shift
            }
        }
        return hostTime - shift
    }

    func appendCursorSample(hostTime: Double, mappedPoint: RecordingCoordinateMapper.MappedPoint) {
        rawCursorSamples.append(
            RawCursorSample(
                hostTime: hostTime,
                x: mappedPoint.x,
                y: mappedPoint.y,
                inside: mappedPoint.insideFrame
            )
        )
    }

    func appendMouseDown(
        hostTime: Double,
        mappedPoint: RecordingCoordinateMapper.MappedPoint,
        button: RecordingEventLog.MouseButton,
        clickCount: Int
    ) {
        rawEvents.append(
            .mouseDown(
                hostTime: hostTime,
                x: mappedPoint.x,
                y: mappedPoint.y,
                button: button,
                clickCount: max(1, clickCount),
                inside: mappedPoint.insideFrame
            )
        )
    }

    func appendMouseUp(
        hostTime: Double,
        mappedPoint: RecordingCoordinateMapper.MappedPoint,
        button: RecordingEventLog.MouseButton
    ) {
        rawEvents.append(
            .mouseUp(
                hostTime: hostTime,
                x: mappedPoint.x,
                y: mappedPoint.y,
                button: button,
                inside: mappedPoint.insideFrame
            )
        )
    }

    func appendScroll(
        hostTime: Double,
        mappedPoint: RecordingCoordinateMapper.MappedPoint,
        deltaX: Double,
        deltaY: Double,
        isPrecise: Bool
    ) {
        rawEvents.append(
            .scroll(
                hostTime: hostTime,
                x: mappedPoint.x,
                y: mappedPoint.y,
                deltaX: deltaX,
                deltaY: deltaY,
                isPrecise: isPrecise,
                inside: mappedPoint.insideFrame
            )
        )
    }

    /// Records ONLY the key-down timestamp; never accepts characters, key codes, or modifiers.
    func appendKeyDownTiming(hostTime: Double) {
        rawEvents.append(.keyDown(hostTime: hostTime))
    }

    /// Records an opt-in display-only shortcut glyph (e.g. `"⌘C"`), never raw key codes.
    func appendShortcut(hostTime: Double, display: String) {
        guard !display.isEmpty else { return }
        rawShortcutEvents.append(RawShortcutEvent(hostTime: hostTime, display: display))
    }

    /// #130: frame (video pixels) and role of the element under the `mouseDown` at the same `hostTime`.
    func appendElementFrame(hostTime: Double, frame: CGRect, role: RecordingEventLog.ElementRole) {
        guard let rect = Self.validRect(frame) else { return }
        rawElementFrames.append((hostTime, rect, role))
    }

    /// #130: caret/selection bounds (video pixels) of the focused text element.
    func appendCaretBounds(hostTime: Double, frame: CGRect) {
        guard let rect = Self.validRect(frame) else { return }
        rawCaretBounds.append((hostTime, rect))
    }

    private static func validRect(_ rect: CGRect) -> RecordingEventLog.EventRect? {
        let r = rect.standardized
        guard r.origin.x.isFinite, r.origin.y.isFinite, r.width.isFinite, r.height.isFinite,
              r.width >= 0, r.height > 0 else { return nil }
        return RecordingEventLog.EventRect(r)
    }

    func appendGeometryUpdate(
        hostTime: Double,
        sourceRectCG: CGRect,
        displayBoundsCG: CGRect,
        scaleFactor: Double
    ) {
        let candidate = RawGeometrySnapshot(
            hostTime: hostTime,
            sourceRect: RecordingEventLog.EventRect(sourceRectCG),
            displayBounds: RecordingEventLog.EventRect(displayBoundsCG),
            scaleFactor: scaleFactor
        )
        if let last = rawGeometryUpdates.last,
           last.sourceRect == candidate.sourceRect,
           last.displayBounds == candidate.displayBounds,
           last.scaleFactor == candidate.scaleFactor {
            return
        }
        rawGeometryUpdates.append(candidate)
    }

    /// Finalizes all captured samples and events against the video clock into a `RecordingEventLog`.
    func buildLog(
        createdAt: Date = .now,
        videoFileName: String,
        source: RecordingEventLog.SourceMetadata,
        videoWidth: Int,
        videoHeight: Int,
        targetFrameRate: Int,
        scaleFactor: Double,
        audio: RecordingEventLog.AudioMetadata,
        keyTimingEnabled: Bool,
        encodedDuration: Double?,
        stopHostTime: Double
    ) -> RecordingEventLog {
        let hasEncodedDuration = encodedDuration.map { $0.isFinite && $0 > 0 } ?? false
        let rawDuration = clock.resolvedDuration(encodedDuration: encodedDuration, stopHostTime: stopHostTime)
        let duration: Double
        if hasEncodedDuration {
            duration = rawDuration
        } else if !segments.isEmpty {
            duration = max(0, segmentVideoTime(forHostTime: stopHostTime, clampBetweenSegments: true) ?? 0)
        } else {
            duration = max(0, rawDuration - totalPausedSeconds)
        }
        let anchor = clock.resolvedAnchorHostTime

        let cursorSamples: [RecordingEventLog.CursorSample] = rawCursorSamples.compactMap { sample in
            guard let t = alignedTimestamp(for: sample.hostTime, anchor: anchor, maxDuration: duration) else {
                return nil
            }
            return RecordingEventLog.CursorSample(t: t, x: sample.x, y: sample.y, inside: sample.inside)
        }

        let events: [RecordingEventLog.InputEvent] = rawEvents.compactMap { event in
            guard let t = alignedTimestamp(for: event.hostTime, anchor: anchor, maxDuration: duration) else {
                return nil
            }
            return switch event {
            case let .mouseDown(_, x, y, button, clickCount, inside):
                .mouseDown(t: t, x: x, y: y, button: button, clickCount: clickCount, inside: inside)
            case let .mouseUp(_, x, y, button, inside):
                .mouseUp(t: t, x: x, y: y, button: button, inside: inside)
            case let .scroll(_, x, y, deltaX, deltaY, isPrecise, inside):
                .scroll(t: t, x: x, y: y, deltaX: deltaX, deltaY: deltaY, isPrecise: isPrecise, inside: inside)
            case .keyDown:
                .keyDown(t: t)
            }
        }

        var geometryUpdates: [RecordingEventLog.SourceGeometrySnapshot] = [source.initialGeometry]
        for update in rawGeometryUpdates {
            guard let t = alignedTimestamp(
                for: update.hostTime,
                anchor: anchor,
                maxDuration: duration,
                clampInsidePause: true
            ) else {
                continue
            }
            let snapshot = RecordingEventLog.SourceGeometrySnapshot(
                t: t,
                sourceRect: update.sourceRect,
                displayBounds: update.displayBounds,
                scaleFactor: update.scaleFactor
            )
            if let last = geometryUpdates.last,
               last.sourceRect == snapshot.sourceRect,
               last.displayBounds == snapshot.displayBounds,
               last.scaleFactor == snapshot.scaleFactor {
                continue
            }
            geometryUpdates.append(snapshot)
        }

        let mappedShortcuts: [RecordingEventLog.ShortcutEvent] = rawShortcutEvents.compactMap { shortcut in
            guard let t = alignedTimestamp(for: shortcut.hostTime, anchor: anchor, maxDuration: duration) else {
                return nil
            }
            return RecordingEventLog.ShortcutEvent(t: t, display: shortcut.display)
        }
        let shortcutEvents: [RecordingEventLog.ShortcutEvent]? = mappedShortcuts.isEmpty ? nil : mappedShortcuts
        let elementFrames: [RecordingEventLog.ElementFrame] = rawElementFrames.compactMap { raw in
            alignedTimestamp(for: raw.hostTime, anchor: anchor, maxDuration: duration)
                .map { RecordingEventLog.ElementFrame(t: $0, frame: raw.frame, role: raw.role) }
        }
        let caretBounds: [RecordingEventLog.CaretBounds] = rawCaretBounds
            .sorted { $0.hostTime < $1.hostTime }
            .compactMap { raw in
                alignedTimestamp(for: raw.hostTime, anchor: anchor, maxDuration: duration)
                    .map { RecordingEventLog.CaretBounds(t: $0, frame: raw.frame) }
            }

        return RecordingEventLog(
            schemaVersion: RecordingEventLog.currentSchemaVersion,
            createdAt: createdAt,
            videoFileName: videoFileName,
            source: source,
            video: RecordingEventLog.VideoMetadata(
                width: videoWidth,
                height: videoHeight,
                targetFrameRate: targetFrameRate,
                duration: duration,
                scaleFactor: scaleFactor,
                showsSystemCursor: false
            ),
            audio: audio,
            keyTimingEnabled: keyTimingEnabled,
            cursorSamples: cursorSamples,
            events: events,
            geometryUpdates: geometryUpdates,
            shortcutEvents: shortcutEvents,
            elementFrames: elementFrames.isEmpty ? nil : elementFrames,
            caretBounds: caretBounds.isEmpty ? nil : caretBounds,
            accessibilityTiming: accessibilityTiming
        )
    }

    /// Writes `log` atomically to `destinationURL`.
    static func write(_ log: RecordingEventLog, to destinationURL: URL) throws {
        let data = try log.encodeJSON()
        try data.write(to: destinationURL, options: .atomic)
    }

    private func alignedTimestamp(
        for hostTime: Double,
        anchor: Double?,
        maxDuration: Double,
        clampInsidePause: Bool = false
    ) -> Double? {
        guard hostTime.isFinite else { return nil }
        let delta: Double
        if !segments.isEmpty {
            guard let videoTime = segmentVideoTime(forHostTime: hostTime, clampBetweenSegments: clampInsidePause) else {
                return nil
            }
            delta = videoTime
        } else {
            guard let anchor,
                  let shiftedHostTime = unpausedHostTime(hostTime, clampInsidePause: clampInsidePause) else { return nil }
            delta = shiftedHostTime - anchor
        }
        if delta < -Self.preStartClampWindowSeconds {
            return nil
        }
        let clampedStart = max(0, delta)
        if maxDuration > 0, clampedStart > maxDuration {
            return maxDuration
        }
        return clampedStart
    }
}
