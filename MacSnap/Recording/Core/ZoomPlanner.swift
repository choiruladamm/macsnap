import Foundation

/// Pure, deterministic shot-based auto-zoom planner converting an F8a `RecordingEventLog` into
/// non-overlapping, keyframed `ZoomSegment` sessions.
///
/// Both planning styles (`config.style`) produce discrete still shots joined by decisive eased
/// transitions (`ZoomCameraTimeline`), snapping zoom to a small palette (full frame `1.0×`,
/// overview `1.4×` / wide `1.25×`, and the user's zoom level) with `≥ 0.3×` intra-session
/// hysteresis and predictive cut timing:
/// - **Follow cursor (`.follow`)**: a click, drag, scroll burst or typing burst opens a zoom;
///   purposeful cursor motion (`> 0.05 frame/s` sustained `≥ 0.15 s`, ignoring sub-0.005 jitter)
///   only extends or steers an open one. Bridges gaps `< 2.0 s`, zooms out ~1.2 s after the last
///   action, and partitions the cursor path offline into long still shots that cut before the
///   cursor leaves the inner 80% safe area.
/// - **Clicks only (`.clicks`, default)**: uses explicit triggers (click, drag, scroll, typing burst,
///   and deliberate hover dwell clusters); cursor motion alone never zooms. Wide stretches stay zoomed
///   at a `1.25×` overview instead of dropping clicks; a cursor lost from the shot for > 1 s is
///   re-framed, and the camera zooms out as soon as it leaves after the last action.
///
/// Both styles: a double-click is framed one palette step tighter, a right-click frames the context
/// menu area down-right of it, and no zoom-out is followed by a zoom-in within ~1 s of full frame.
///
/// Element-aware (#130, only when the log carries Accessibility data): in Clicks only, typing is aimed at the
/// logged caret instead of the last click, unless that plan would be weaker (lower zoom, or a click, caret or
/// cursor lost) than the plan without it; then, in both styles, a held shot shifts the minimum needed to show
/// clicked elements and carets without changing zoom or timing or losing anything it shows. Without that data
/// the plan is unchanged.
nonisolated enum ZoomPlanner {
    private struct FocusWaypoint {
        let time: Double
        let focus: ZoomFocusPoint
        let source: ZoomSegment.Source
        let forcedMaxZoom: Double?
        /// `mouseDown` with `clickCount >= 2`: framed one palette step tighter than a single click.
        let isDoubleClick: Bool

        init(
            time: Double,
            focus: ZoomFocusPoint,
            source: ZoomSegment.Source,
            forcedMaxZoom: Double? = nil,
            isDoubleClick: Bool = false
        ) {
            self.time = time
            self.focus = focus
            self.source = source
            self.forcedMaxZoom = forcedMaxZoom
            self.isDoubleClick = isDoubleClick
        }
    }

    private struct ZoomPalette {
        let userZoom: Double
        let midZoom: Double?
        let wideZoom: Double

        init(config: ZoomPlannerConfig) {
            let upper = max(1.0, config.zoomLevel)
            let wide = min(max(1.0, config.minAdaptiveZoomLevel), upper)
            self.userZoom = upper
            self.wideZoom = wide
            if upper - 1.40 >= ZoomPlanner.minIntraSessionZoomDelta - 1e-6 && 1.40 > wide + 1e-6 {
                self.midZoom = 1.40
            } else {
                self.midZoom = nil
            }
        }

        /// Candidate zoom levels ordered from tightest to widest.
        var allLevelsDescending: [Double] {
            var levels: [Double] = [userZoom]
            if let midZoom {
                levels.append(midZoom)
            }
            if wideZoom < (levels.last ?? userZoom) - 1e-6 {
                levels.append(wideZoom)
            }
            return levels
        }

        /// Candidate zoom levels allowed after `previousZoom` without violating the `≥ 0.3×` rule.
        func allowedLevels(after previousZoom: Double?) -> [Double] {
            guard let prev = previousZoom else { return allLevelsDescending }
            return allLevelsDescending.filter { z in
                abs(z - prev) < 1e-6 || abs(z - prev) >= ZoomPlanner.minIntraSessionZoomDelta - 1e-6
            }
        }
    }

    private struct FitResult {
        let fits: Bool
        let center: ZoomFocusPoint
    }

    private struct ClickShot {
        var actionStartTime: Double
        var actionEndTime: Double
        var points: [ZoomFocusPoint]
        var hasDrag: Bool
        var zoom: Double
        var center: ZoomFocusPoint
        var cutTime: Double
    }

    private struct FollowPathPoint {
        let t: Double
        let focus: ZoomFocusPoint
        let isClick: Bool
        let isDrag: Bool
        var speed: Double
        var isDoubleClick = false
    }

    private struct FollowShot {
        var departureIndex: Int
        var landingIndex: Int
        var endIndex: Int
        var points: [ZoomFocusPoint]
        var firstClickTime: Double?
        var lastClickTime: Double?
        var zoom: Double
        var center: ZoomFocusPoint
        var cutTime: Double
    }

    private struct AttentionTrigger {
        let startTime: Double
        let endTime: Double
        let waypoints: [FocusWaypoint]
        let source: ZoomSegment.Source
        /// Lone cursor dwells may extend an already-active in-viewport session, but cannot start one.
        let canStartSession: Bool
        /// Outcome-aware (#129): a full-screen change caps the hold and the next action starts a new session.
        var tailHoldCap: Double? = nil
        var endsSession = false
        /// #129 (Clicks only): a no-change click the cursor left at once may merge into a session but never
        /// opens one. Follow ignores it: its span chunking moves too much when an opening click goes away.
        var opensSession = true

        var focus: ZoomFocusPoint {
            waypoints.first?.focus ?? .center
        }

        var lastFocus: ZoomFocusPoint {
            waypoints.last?.focus ?? focus
        }
    }

    private struct MutableSession {
        var startTime: Double
        var lastActivityTime: Double
        var endTime: Double
        var waypoints: [FocusWaypoint]
        var primarySource: ZoomSegment.Source

        var firstFocus: ZoomFocusPoint {
            waypoints.first?.focus ?? .center
        }

        var latestFocus: ZoomFocusPoint {
            waypoints.last?.focus ?? .center
        }
    }

    private struct PointerAnchor {
        let startTime: Double
        let endTime: Double
        let focus: ZoomFocusPoint
    }

    private struct NormalizedSample {
        let t: Double
        let focus: ZoomFocusPoint
        let inside: Bool
    }

    private struct ActivityInterval {
        let startTime: Double
        let endTime: Double
        let focus: ZoomFocusPoint
        let source: ZoomSegment.Source
        let isDiscrete: Bool
        let clickTimes: [Double]
        var tailHoldCap: Double? = nil
        var endsSession = false
    }

    private struct FollowSpan {
        /// Earliest zoom-in cut: one move ahead of `pathStartTime` so the move can land before the action.
        var startTime: Double
        /// Opening action minus lead-in: the cursor path (and the first shot's framing) starts here, so
        /// the cursor's approach before the action never pulls the frame (#127).
        var pathStartTime: Double
        var lastActivityTime: Double
        var endTime: Double
        var primarySource: ZoomSegment.Source
        var initialFocus: ZoomFocusPoint
        var clickTimes: [Double]
        var discreteWaypoints: [FocusWaypoint]
    }

    private static let speedLookbackSeconds = 0.08
    private static let dragWaypointIntervalSeconds = 0.25
    private static let minTrimmedTailSeconds = 0.45
    private static let outroZoomOutMarginSeconds = 1.0
    /// Minimum zoom change allowed between consecutive shots inside a session.
    private static let minIntraSessionZoomDelta = 0.30
    /// Safe-area margin per side (0.10 => inner 80% of the viewport).
    private static let shotSafeMargin = 0.10
    /// Minimum stillness between consecutive camera transitions (with safety margin above 1.0 s).
    private static let minShotStillnessSeconds = 1.05
    /// A cut must settle at least this long before its segment ends; otherwise it is dropped so the
    /// camera never snaps into a pan right before zooming out.
    private static let minEndHoldSeconds = 0.6
    /// Minimum target shot length before merging into a wider shot.
    private static let minShotLengthSeconds = 1.20
    /// Minimum pure-pan displacement so every emitted move clearly lasts 0.35–0.8 s.
    private static let minPurePanDistance = 0.04
    /// Rapid cross-screen gap threshold (~D_max 0.68 + stillness 1.0 + settleLead 0.15).
    private static let rapidWideJumpGapSeconds = 1.85
    /// Shortest full-frame stretch allowed between a zoom-out and the next zoom-in.
    private static let minFullFrameSeconds = 1.0
    /// Typical context-menu size as a fraction of the frame (right-click framing).
    private static let contextMenuWidth = 0.10
    private static let contextMenuHeight = 0.20
    /// Clicks only: cursor outside the zoomed frame this long inside a session makes the camera widen or re-frame.
    private static let cursorLostReframeSeconds = 1.0
    /// Clicks only: the shortest hold after the last action when the cursor leaves the shot early.
    /// Clicks only (#127): how long the cursor stays out of the held shot before the early zoom-out.
    private static let cursorLeftConfirmSeconds = 0.25
    /// A double-click's first press comes at most this long before the one with `clickCount >= 2`.
    private static let doubleClickGestureWindowSeconds = 0.6
    private static let cursorLeftMinHoldSeconds = 0.9
    /// #129: a no-change click whose cursor moves this far (normalized) this soon after release opens no zoom.
    private static let noChangeDepartureSeconds = 0.6
    private static let noChangeDeparturePoints = 120.0
    /// #129: hold after a full-screen change settles before zooming out to show the new screen.
    private static let fullScreenChangeHoldSeconds = 0.7
    /// #130: a caret logged this long before a typing burst's first key still places it.
    private static let caretLookbackSeconds = 0.6
    /// #130: element-to-click time match (both carry the click's own host time).
    private static let elementClickMatchSeconds = 0.002
    /// #130: gap kept between a framed element and the shot edge, as a fraction of the shot.
    private static let elementFramePad = 0.02
    /// #130: a logged caret rect larger than this (fraction of the frame) is not a caret.
    private static let maxCaretHeightFraction = 0.08
    private static let maxCaretWidthFraction = 0.25
    /// #130: the shot may move onto the typed text this long before the caret is logged.
    static let caretLeadSeconds = 1.0

    // Follow-cursor constants
    private static let followMotionSpeedThreshold = 0.05
    private static let followMotionMinDurationSeconds = 0.15
    private static let followJitterFloor = 0.005
    private static let followMinTravelDistance = 0.010
    private static let followBridgeGapSeconds = 2.0
    private static let followIdleZoomOutSeconds = 1.2
    /// Hold after purposeful motion inside an active span (motion never opens one).
    private static let followMotionHoldSeconds = 0.8
    /// Typing holds the shot longer than other activity (#45): people pause to read what they typed,
    /// so the camera zooms out no sooner than this after the last key-down, in both modes.
    static let typingIdleZoomOutSeconds = 3.2
    /// Spans closer than this are bridged; `bridgeShortFullFrameGaps` then catches the rest so no
    /// zoom-out is followed by a zoom-in within ~1 s of full frame (pumping).
    private static let followMinUnzoomedSegmentGapSeconds = 1.8
    private static let followOutroZoomOutMarginSeconds = ZoomCameraTimeline.maxZoomOutTransitionDuration + 0.1
    private static let followGridStepSeconds = 0.05
    private static let followFastTransitSpeed = 0.30
    private static let followFastTransitMaxDuration = 1.30
    private static let followFastTransitMinDistance = 0.22

    /// `outcomes` (#129, from `ZoomActionOutcome.analyze`) are optional: with none the plan is unchanged.
    static func plan(
        log: RecordingEventLog,
        config: ZoomPlannerConfig = .default,
        outcomes: [ZoomActionOutcome] = []
    ) -> [ZoomSegment] {
        let width = Double(log.video.width)
        let height = Double(log.video.height)
        let rawDuration = log.video.duration
        guard width.isFinite, height.isFinite, rawDuration.isFinite,
              width > 0, height > 0, rawDuration > 0,
              config.zoomLevel.isFinite, config.zoomLevel > 1.0 else {
            return []
        }

        // #130 (Clicks only; Follow's shots follow the pointer, so a caret cannot re-aim them): caret data may only
        // re-aim typing, and a plan it makes weaker than the plan without it is dropped for the whole log.
        let carets = accessibilityCarets(in: log)
        func planStyle(carets: [(t: Double, focus: ZoomFocusPoint)]) -> [ZoomSegment] {
            switch config.style {
            case .follow:
                let segments = planFollow(
                    log: log,
                    videoWidth: width,
                    videoHeight: height,
                    duration: rawDuration,
                    config: config,
                    outcomes: outcomes
                )
                return bridgeShortFullFrameGaps(segments)
            case .clicks:
                // Clicks only bridges at the session level (`bridgePumpingSessions`) so back-to-back
                // sessions keep their predictive cut timing.
                return planClicks(
                    log: log,
                    videoWidth: width,
                    videoHeight: height,
                    duration: rawDuration,
                    config: config,
                    outcomes: outcomes,
                    carets: carets
                )
            }
        }
        var segments = planStyle(carets: [])
        if !carets.isEmpty && config.style == .clicks {
            let aimed = planStyle(carets: carets)
            if !isWeaker(aimed, than: segments, log: log, carets: carets) {
                segments = aimed
            }
        }
        return frameAccessibilityTargets(segments, log: log, carets: carets)
    }

    /// #130: logged caret positions (normalized), sorted by time. A rect taller than a few lines or wider than a
    /// quarter of the frame is a selection or a bogus read, not a caret, and is dropped.
    private static func accessibilityCarets(in log: RecordingEventLog) -> [(t: Double, focus: ZoomFocusPoint)] {
        let width = Double(log.video.width)
        let height = Double(log.video.height)
        return (log.caretBounds ?? []).compactMap { caret -> (t: Double, focus: ZoomFocusPoint)? in
            let f = caret.frame
            let x = f.x + f.width * 0.5
            let y = f.y + f.height * 0.5
            guard caret.t.isFinite, caret.t >= 0, caret.t <= log.video.duration, x.isFinite, y.isFinite,
                  f.height > 0, f.height <= height * maxCaretHeightFraction, f.width >= 0, f.width <= width * maxCaretWidthFraction,
                  x >= 0, x <= width, y >= 0, y <= height else { return nil }
            return (caret.t, ZoomFocusPoint(x: x / width, y: y / height))
        }
        .sorted { $0.t < $1.t }
    }

    /// Planned (not eased) camera rect at `t`; full frame outside every segment.
    private static func plannedRect(_ segments: [ZoomSegment], at t: Double) -> CameraRect {
        guard let segment = segments.first(where: { $0.contains(time: t) }) else { return .fullFrame }
        let focus = segment.focus(at: t)
        return CameraRect.clamped(centerX: focus.x, centerY: focus.y, zoom: segment.targetZoomLevel(at: t))
    }

    /// #130: `candidate` is weaker than `base` when it zooms out further at any moment (10 Hz), or loses a click,
    /// caret or cursor sample that `base` framed. A cursor sample is exempt while a caret logged within the typing
    /// hold (or up to `caretLeadSeconds` ahead, the move onto the text) is in `candidate`'s shot: typed text
    /// outranks an idle pointer (#140).
    private static func isWeaker(
        _ candidate: [ZoomSegment],
        than base: [ZoomSegment],
        log: RecordingEventLog,
        carets: [(t: Double, focus: ZoomFocusPoint)]
    ) -> Bool {
        var t = 0.0
        while t <= log.video.duration {
            if plannedRect(candidate, at: t).width > plannedRect(base, at: t).width + 1e-6 { return true }
            t += 0.1
        }
        let width = Double(log.video.width)
        let height = Double(log.video.height)
        var points = carets
        for event in log.events {
            if case let .mouseDown(ct, x, y, _, _, inside) = event, inside, ct.isFinite, x.isFinite, y.isFinite {
                points.append((ct, ZoomFocusPoint(x: x / width, y: y / height)))
            }
        }
        func lost(_ point: ZoomFocusPoint, at t: Double) -> Bool {
            isPoint(point, insideRect: plannedRect(base, at: t), margin: 0.0)
                && !isPoint(point, insideRect: plannedRect(candidate, at: t), margin: 0.0)
        }
        if points.contains(where: { lost($0.focus, at: $0.t) }) { return true }
        return log.cursorSamples.contains { sample in
            guard sample.inside, sample.t.isFinite, sample.x.isFinite, sample.y.isFinite else { return false }
            let point = ZoomFocusPoint(x: sample.x / width, y: sample.y / height)
            guard lost(point, at: sample.t) else { return false }
            let rect = plannedRect(candidate, at: sample.t)
            return !carets.contains {
                $0.t <= sample.t + caretLeadSeconds && sample.t - $0.t <= typingIdleZoomOutSeconds
                    && isPoint($0.focus, insideRect: rect, margin: 0.0)
            }
        }
    }

    /// #130: shifts each held shot (one pose, across keyframes and adjacent segments) the minimum needed to show the
    /// elements clicked and the carets logged during it. Zoom and timing never change. A click in the shot's safe
    /// area stays in it, and a caret or cursor sample that is in the shot stays in it.
    /// Elements larger than the shot's inner 80% (window-sized), not under their click, or of a role a click often
    /// changes (`other`, `menuItem`) are ignored. When elements and carets cannot all be shown, elements alone, then
    /// carets alone are tried; otherwise the shot stays put. With no AX data the segments are returned unchanged.
    private static func frameAccessibilityTargets(
        _ segments: [ZoomSegment],
        log: RecordingEventLog,
        carets: [(t: Double, focus: ZoomFocusPoint)]
    ) -> [ZoomSegment] {
        guard !segments.isEmpty, !(log.elementFrames ?? []).isEmpty || !carets.isEmpty else { return segments }
        let width = Double(log.video.width)
        let height = Double(log.video.height)
        var clicks: [(t: Double, point: ZoomFocusPoint)] = []
        for event in log.events {
            if case let .mouseDown(t, x, y, _, _, inside) = event, inside, t.isFinite,
               x.isFinite, y.isFinite, x >= 0, x <= width, y >= 0, y <= height {
                clicks.append((t, ZoomFocusPoint(x: x / width, y: y / height)))
            }
        }
        let tolerance = 2.0
        let elements: [(t: Double, rect: CameraRect)] = (log.elementFrames ?? []).compactMap { element in
            let f = element.frame
            guard element.role != .other, element.role != .menuItem,
                  f.x.isFinite, f.y.isFinite, f.width.isFinite, f.height.isFinite, f.width > 0, f.height > 0,
                  let click = clicks.first(where: { abs($0.t - element.t) <= elementClickMatchSeconds }),
                  click.point.x * width >= f.x - tolerance, click.point.x * width <= f.x + f.width + tolerance,
                  click.point.y * height >= f.y - tolerance, click.point.y * height <= f.y + f.height + tolerance
            else { return nil }
            return (click.t, CameraRect(x: f.x / width, y: f.y / height, width: f.width / width, height: f.height / height))
        }
        guard !elements.isEmpty || !carets.isEmpty else { return segments }
        let cursor = log.cursorSamples.filter { $0.inside && $0.t.isFinite && $0.x.isFinite && $0.y.isFinite }
            .map { (t: $0.t, point: ZoomFocusPoint(x: $0.x / width, y: $0.y / height)) }

        // Each shot as (segment, keyframe or nil for the segment's own focus), grouped into holds of one pose.
        typealias Shot = (segment: Int, keyframe: Int?, start: Double, end: Double, rect: CameraRect)
        var holds: [[Shot]] = []
        for (segmentIndex, segment) in segments.enumerated() {
            var shots: [Shot] = []
            if segment.focusKeyframes.isEmpty {
                let rect = CameraRect.clamped(centerX: segment.focus.x, centerY: segment.focus.y, zoom: segment.zoomLevel)
                shots.append((segmentIndex, nil, segment.startTime, segment.endTime, rect))
            } else {
                let keyframes = segment.focusKeyframes
                for (index, keyframe) in keyframes.enumerated() {
                    let zoom = keyframe.zoomFactor.map { max(1.0, segment.zoomLevel * min(max($0, 0.1), 1.0)) } ?? segment.zoomLevel
                    let rect = CameraRect.clamped(centerX: keyframe.focus.x, centerY: keyframe.focus.y, zoom: zoom)
                    let start = index == 0 ? segment.startTime : keyframe.time
                    let end = index + 1 < keyframes.count ? keyframes[index + 1].time : segment.endTime
                    shots.append((segmentIndex, index, start, end, rect))
                }
            }
            for shot in shots {
                if let last = holds.last?.last, last.rect == shot.rect, shot.start - last.end <= 0.02 {
                    holds[holds.count - 1].append(shot)
                } else {
                    holds.append([shot])
                }
            }
        }

        var result = segments
        var changed = Set<Int>()
        for hold in holds {
            let rect = hold[0].rect
            let start = hold[0].start
            let end = hold[hold.count - 1].end
            let span = rect.width
            guard span < 1.0 - 1e-6 else { continue }
            let pad = span * elementFramePad
            let caretPad = span * shotSafeMargin
            let inner = span * (1.0 - 2.0 * shotSafeMargin)
            typealias Box = (minX: Double, maxX: Double, minY: Double, maxY: Double)
            let elementBoxes: [Box] = elements.filter {
                $0.t >= start && $0.t <= end && $0.rect.width + 2 * pad <= inner && $0.rect.height + 2 * pad <= inner
            }.map { ($0.rect.x - pad, $0.rect.x + $0.rect.width + pad, $0.rect.y - pad, $0.rect.y + $0.rect.height + pad) }
            let holdCarets = carets.filter { $0.t >= start && $0.t <= end }
            let shownCarets = holdCarets.filter { isPoint($0.focus, insideRect: rect, margin: 0.0) }
            let caretBoxes: [Box] = holdCarets.filter { !isPoint($0.focus, insideRect: rect, margin: 0.0) }
                .map { ($0.focus.x - caretPad, $0.focus.x + caretPad, $0.focus.y - caretPad, $0.focus.y + caretPad) }
            func shows(_ box: Box) -> Bool {
                box.minX >= rect.x - 1e-9 && box.maxX <= rect.x + span + 1e-9 && box.minY >= rect.y - 1e-9 && box.maxY <= rect.y + span + 1e-9
            }
            guard !elementBoxes.allSatisfy(shows) || !caretBoxes.isEmpty else { continue }

            // Constraints every candidate keeps: each click in the safe area, and each shown caret and cursor sample
            // stays in the shot for the whole hold.
            var keeps: [Box] = shownCarets.map { ($0.focus.x, $0.focus.x, $0.focus.y, $0.focus.y) }
            let holdClicks = clicks.filter { $0.t >= start && $0.t <= end }
            for click in holdClicks {
                let margin = isPoint(click.point, insideRect: rect, margin: shotSafeMargin) ? span * shotSafeMargin : 0.0
                guard margin > 0 || isPoint(click.point, insideRect: rect, margin: 0.0) else { continue }
                keeps.append((click.point.x - margin, click.point.x + margin, click.point.y - margin, click.point.y + margin))
            }
            for sample in cursor where sample.t >= start && sample.t <= end && isPoint(sample.point, insideRect: rect, margin: 0.0) {
                keeps.append((sample.point.x, sample.point.x, sample.point.y, sample.point.y))
            }
            func origin(showing targets: [Box]) -> (x: Double, y: Double)? {
                var lo = (x: 0.0, y: 0.0)
                var hi = (x: 1.0 - span, y: 1.0 - span)
                for box in keeps + targets {
                    lo.x = max(lo.x, min(1.0, box.maxX) - span)
                    hi.x = min(hi.x, max(0.0, box.minX))
                    lo.y = max(lo.y, min(1.0, box.maxY) - span)
                    hi.y = min(hi.y, max(0.0, box.minY))
                }
                guard lo.x <= hi.x + 1e-9, lo.y <= hi.y + 1e-9 else { return nil }
                return (min(max(rect.x, lo.x), hi.x), min(max(rect.y, lo.y), hi.y))
            }
            guard let shifted = origin(showing: elementBoxes + caretBoxes)
                ?? (caretBoxes.isEmpty ? nil : origin(showing: elementBoxes))
                ?? (elementBoxes.isEmpty ? nil : origin(showing: caretBoxes)),
                abs(shifted.x - rect.x) + abs(shifted.y - rect.y) > 1e-9 else { continue }
            let center = ZoomFocusPoint(x: shifted.x + span * 0.5, y: shifted.y + span * 0.5)
            for shot in hold {
                if let keyframe = shot.keyframe {
                    let old = result[shot.segment].focusKeyframes[keyframe]
                    result[shot.segment].focusKeyframes[keyframe] = ZoomFocusKeyframe(
                        time: old.time, focus: center, zoomFactor: old.zoomFactor, isPanEaseOut: old.isPanEaseOut
                    )
                    if keyframe == 0 { result[shot.segment].focus = center }
                } else {
                    result[shot.segment].focus = center
                }
                changed.insert(shot.segment)
            }
        }
        for index in changed {
            let segment = result[index]
            result[index] = ZoomSegment(
                id: deterministicUUID(
                    index: index,
                    startTime: segment.startTime,
                    endTime: segment.endTime,
                    zoomLevel: segment.zoomLevel,
                    focus: segment.focus,
                    keyframes: segment.focusKeyframes
                ),
                startTime: segment.startTime,
                endTime: segment.endTime,
                zoomLevel: segment.zoomLevel,
                focus: segment.focus,
                focusKeyframes: segment.focusKeyframes,
                source: segment.source
            )
        }
        return result
    }

    /// Follow anti-pump (#127): when a zoom-out would leave under `minFullFrameSeconds` of full frame before
    /// the next zoom-in, hold the earlier segment until the next one starts so the camera pans instead.
    private static func bridgeShortFullFrameGaps(_ segments: [ZoomSegment]) -> [ZoomSegment] {
        guard segments.count > 1 else { return segments }
        var result = segments
        for idx in 0..<(result.count - 1) {
            let prev = result[idx]
            let next = result[idx + 1]
            let gap = next.startTime - prev.endTime
            guard gap > 0.02 else { continue }
            let zoomOut = ZoomCameraTimeline.transitionDuration(
                fromCenter: prev.focus(at: prev.endTime),
                fromZoom: prev.targetZoomLevel(at: prev.endTime),
                toCenter: .center,
                toZoom: 1.0
            )
            guard gap - zoomOut < minFullFrameSeconds else { continue }
            result[idx] = ZoomSegment(
                id: deterministicUUID(
                    index: idx,
                    startTime: prev.startTime,
                    endTime: next.startTime,
                    zoomLevel: prev.zoomLevel,
                    focus: prev.focus,
                    keyframes: prev.focusKeyframes
                ),
                startTime: prev.startTime,
                endTime: next.startTime,
                zoomLevel: prev.zoomLevel,
                focus: prev.focus,
                focusKeyframes: prev.focusKeyframes,
                source: prev.source
            )
        }
        return result
    }

    private static func planClicks(
        log: RecordingEventLog,
        videoWidth: Double,
        videoHeight: Double,
        duration: Double,
        config: ZoomPlannerConfig,
        outcomes: [ZoomActionOutcome],
        carets: [(t: Double, focus: ZoomFocusPoint)]
    ) -> [ZoomSegment] {
        let triggers = extractTriggers(
            events: log.events,
            cursorSamples: log.cursorSamples,
            videoWidth: videoWidth,
            videoHeight: videoHeight,
            duration: duration,
            config: config,
            includeDwells: true,
            outcomes: outcomes,
            scaleFactor: log.video.scaleFactor,
            carets: carets
        )
        guard !triggers.isEmpty else { return [] }

        let rawSessions = buildSessions(triggers: triggers, duration: duration, config: config)
        guard !rawSessions.isEmpty else { return [] }

        let bridgedSessions = bridgePumpingSessions(rawSessions, config: config)
        return emitSegments(
            from: bridgedSessions,
            samples: normalizeCursorSamples(
                log.cursorSamples,
                videoWidth: videoWidth,
                videoHeight: videoHeight,
                duration: duration
            ),
            duration: duration,
            config: config,
            carets: carets
        )
    }

    // MARK: - Stage 1: Attention Signal Extraction

    private static func normalizeCursorSamples(
        _ cursorSamples: [RecordingEventLog.CursorSample],
        videoWidth: Double,
        videoHeight: Double,
        duration: Double
    ) -> [NormalizedSample] {
        cursorSamples
            .enumerated()
            .filter { _, sample in
                sample.t.isFinite && sample.x.isFinite && sample.y.isFinite
                    && sample.t >= 0 && sample.t <= duration
            }
            .sorted { lhs, rhs in
                if lhs.element.t != rhs.element.t {
                    return lhs.element.t < rhs.element.t
                }
                return lhs.offset < rhs.offset
            }
            .map { _, sample in
                let inBounds = sample.inside
                    && sample.x >= 0 && sample.x <= videoWidth
                    && sample.y >= 0 && sample.y <= videoHeight
                return NormalizedSample(
                    t: sample.t,
                    focus: ZoomFocusPoint(
                        pixelX: sample.x,
                        pixelY: sample.y,
                        videoWidth: videoWidth,
                        videoHeight: videoHeight
                    ),
                    inside: inBounds
                )
            }
    }

    private static func extractTriggers(
        events: [RecordingEventLog.InputEvent],
        cursorSamples: [RecordingEventLog.CursorSample],
        videoWidth: Double,
        videoHeight: Double,
        duration: Double,
        config: ZoomPlannerConfig,
        includeDwells: Bool,
        outcomes: [ZoomActionOutcome],
        scaleFactor: Double,
        carets: [(t: Double, focus: ZoomFocusPoint)]
    ) -> [AttentionTrigger] {
        let pointsWide = videoWidth / max(1.0, scaleFactor)
        let pointsHigh = videoHeight / max(1.0, scaleFactor)
        let outcomeByTime = Dictionary(outcomes.map { ($0.time, $0) }, uniquingKeysWith: { first, _ in first })
        let validEvents = events
            .enumerated()
            .filter { _, event in isValidEvent(event, duration: duration) }
            .sorted { lhs, rhs in
                if lhs.element.timestamp != rhs.element.timestamp {
                    return lhs.element.timestamp < rhs.element.timestamp
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)

        let normalizedSamples = normalizeCursorSamples(
            cursorSamples,
            videoWidth: videoWidth,
            videoHeight: videoHeight,
            duration: duration
        )

        var triggers: [AttentionTrigger] = []
        var clicksForCaret: [(t: Double, focus: ZoomFocusPoint)] = []
        var pointerAnchors: [PointerAnchor] = []
        var keyTimes: [Double] = []
        var scrollPoints: [(t: Double, focus: ZoomFocusPoint, magnitude: Double)] = []

        // 1a. Extract clicks and drags by pairing mouseDown with matching mouseUp.
        typealias MouseDown = (t: Double, focus: ZoomFocusPoint, button: RecordingEventLog.MouseButton, clickCount: Int)
        var activeDowns: [RecordingEventLog.MouseButton: MouseDown] = [:]
        var mousePairs: [(down: MouseDown, upTime: Double?, endFocus: ZoomFocusPoint)] = []

        for event in validEvents {
            switch event {
            case let .mouseDown(t, x, y, button, clickCount, inside):
                guard inside, x >= 0, x <= videoWidth, y >= 0, y <= videoHeight else { continue }
                let focus = ZoomFocusPoint(pixelX: x, pixelY: y, videoWidth: videoWidth, videoHeight: videoHeight)
                if let previous = activeDowns[button] {
                    mousePairs.append((previous, nil, previous.focus))
                }
                activeDowns[button] = (t: t, focus: focus, button: button, clickCount: clickCount)
                clicksForCaret.append((t: t, focus: focus))
            case let .mouseUp(t, x, y, button, inside):
                if let down = activeDowns.removeValue(forKey: button) {
                    let upInside = inside && x >= 0 && x <= videoWidth && y >= 0 && y <= videoHeight
                    let endFocus = upInside
                        ? ZoomFocusPoint(pixelX: x, pixelY: y, videoWidth: videoWidth, videoHeight: videoHeight)
                        : down.focus
                    mousePairs.append((down, max(down.t, t), endFocus))
                }
            case let .scroll(t, x, y, deltaX, deltaY, isPrecise, inside):
                guard inside, x >= 0, x <= videoWidth, y >= 0, y <= videoHeight else { continue }
                let rawMag = hypot(deltaX, deltaY)
                guard rawMag.isFinite, rawMag > 0 else { continue }
                let normalizedMag = isPrecise ? rawMag : rawMag * 8.0
                let focus = ZoomFocusPoint(pixelX: x, pixelY: y, videoWidth: videoWidth, videoHeight: videoHeight)
                scrollPoints.append((t: t, focus: focus, magnitude: normalizedMag))
            case let .keyDown(t):
                keyTimes.append(t)
            }
        }
        for (_, remaining) in activeDowns.sorted(by: { lhs, rhs in
            if lhs.value.t != rhs.value.t {
                return lhs.value.t < rhs.value.t
            }
            return lhs.key.rawValue < rhs.key.rawValue
        }) {
            mousePairs.append((remaining, nil, remaining.focus))
        }
        mousePairs.sort { $0.down.t < $1.down.t }

        for pair in mousePairs {
            let downTime = pair.down.t
            let startFocus = pair.down.focus
            if let upTime = pair.upTime, upTime > downTime {
                let dragWaypoints = sampleDragWaypoints(
                    startTime: downTime,
                    endTime: upTime,
                    startFocus: startFocus,
                    endFocus: pair.endFocus,
                    samples: normalizedSamples,
                    config: config
                )
                let maxTravel = dragWaypoints.reduce(0.0) { acc, wp in
                    max(acc, startFocus.distance(to: wp.focus))
                }
                if maxTravel >= config.dragMinDistance {
                    triggers.append(
                        applyOutcome(
                            outcomeByTime[downTime],
                            to: AttentionTrigger(
                                startTime: downTime,
                                endTime: upTime,
                                waypoints: dragWaypoints,
                                source: .drag,
                                canStartSession: true
                            )
                        )
                    )
                    pointerAnchors.append(PointerAnchor(startTime: downTime, endTime: upTime, focus: startFocus))
                    pointerAnchors.append(PointerAnchor(startTime: upTime, endTime: upTime, focus: pair.endFocus))
                    continue
                }
            }

            var clickWaypoints = [
                FocusWaypoint(time: downTime, focus: startFocus, source: .click, isDoubleClick: pair.down.clickCount >= 2),
            ]
            let outcome = outcomeByTime[downTime]
            if pair.down.button == .right {
                // A context menu opens down-right of the cursor: frame that area too, not just the click.
                // 2 ms later so Follow's path keeps it as its own point instead of folding it into the click.
                clickWaypoints.append(FocusWaypoint(time: downTime + 0.002, focus: contextMenuFocus(for: startFocus), source: .click))
            }
            let upTime = pair.upTime ?? downTime
            // #129: a click that changed nothing at all and that the cursor left right away opens no zoom
            // (it may still keep one going, like any click). Distance in points, so it holds on small recordings.
            let departedAtOnce = outcome?.kind == .noChange && outcome?.changedCells == 0 && normalizedSamples.contains {
                $0.inside && $0.t > upTime && $0.t <= upTime + noChangeDepartureSeconds
                    && hypot(($0.focus.x - startFocus.x) * pointsWide, ($0.focus.y - startFocus.y) * pointsHigh) > noChangeDeparturePoints
            }
            triggers.append(
                applyOutcome(
                    outcome,
                    to: AttentionTrigger(
                        startTime: downTime,
                        // Press-and-hold: the hold counts from the release, not the press.
                        endTime: max(clickWaypoints.last?.time ?? downTime, upTime),
                        waypoints: clickWaypoints,
                        source: .click,
                        canStartSession: true,
                        opensSession: !departedAtOnce
                    )
                )
            )
            pointerAnchors.append(
                PointerAnchor(
                    startTime: downTime,
                    endTime: pair.upTime ?? downTime,
                    focus: startFocus
                )
            )
        }

        // 1b. Extract scroll bursts.
        let scrollTriggers = extractScrollBursts(scrollPoints: scrollPoints, config: config)
        for trigger in scrollTriggers {
            triggers.append(trigger)
            pointerAnchors.append(
                PointerAnchor(startTime: trigger.startTime, endTime: trigger.endTime, focus: trigger.focus)
            )
        }

        // 1c. Extract typing bursts.
        let bursts = extractTypingBursts(keyTimes: keyTimes, maxGap: config.typingBurstMaxGapSeconds)
        for burst in bursts where burst.count >= config.typingBurstMinKeyCount {
            // #130: the logged caret replaces the guess; it moves the focus only, never adds waypoints.
            let focus = caretFocus(forBurst: (burst.start, burst.end), carets: carets) ?? resolveTypingFocus(
                at: burst.start,
                clicks: clicksForCaret,
                samples: normalizedSamples,
                lookbackSeconds: config.typingCaretLookbackSeconds
            )
            triggers.append(
                AttentionTrigger(
                    startTime: burst.start,
                    endTime: burst.end,
                    waypoints: [FocusWaypoint(time: burst.start, focus: focus, source: .typing)],
                    source: .typing,
                    canStartSession: true
                )
            )
        }

        // 1d. Derive cursor dwell triggers purely from cursorSamples (used by Clicks only).
        if includeDwells {
            pointerAnchors.sort { $0.startTime < $1.startTime }
            let dwellTriggers = extractCursorDwells(
                samples: normalizedSamples,
                pointerAnchors: pointerAnchors,
                config: config
            )
            triggers.append(contentsOf: dwellTriggers)
        }

        triggers.sort { lhs, rhs in
            if lhs.startTime != rhs.startTime {
                return lhs.startTime < rhs.startTime
            }
            let lhsRank = sourceSortRank(lhs.source)
            let rhsRank = sourceSortRank(rhs.source)
            if lhsRank != rhsRank {
                return lhsRank < rhsRank
            }
            return lhs.endTime < rhs.endTime
        }

        return triggers
    }

    /// #129: hold until the UI settles (the settle counts as activity, so the usual hold is the reading
    /// beat after it); a full-screen change instead zooms out once it settles and closes the session.
    private static func applyOutcome(
        _ outcome: ZoomActionOutcome?,
        to trigger: AttentionTrigger
    ) -> AttentionTrigger {
        guard let outcome else { return trigger }
        switch outcome.kind {
        case .noChange:
            return trigger
        case .local, .remote:
            return AttentionTrigger(
                startTime: trigger.startTime,
                endTime: max(trigger.endTime, outcome.settleTime),
                waypoints: trigger.waypoints,
                source: trigger.source,
                canStartSession: trigger.canStartSession,
                opensSession: trigger.opensSession
            )
        case .fullScreen:
            var capped = trigger
            capped.tailHoldCap = max(0.0, outcome.settleTime - trigger.endTime) + fullScreenChangeHoldSeconds
            capped.endsSession = true
            return capped
        }
    }

    /// Far corner of the context menu a right-click opens down-right of `click`.
    private static func contextMenuFocus(for click: ZoomFocusPoint) -> ZoomFocusPoint {
        ZoomFocusPoint(x: click.x + contextMenuWidth, y: click.y + contextMenuHeight).clampedUnit
    }

    private static func isValidEvent(_ event: RecordingEventLog.InputEvent, duration: Double) -> Bool {
        let t = event.timestamp
        guard t.isFinite, t >= 0, t <= duration else { return false }
        switch event {
        case let .mouseDown(_, x, y, _, _, _),
             let .mouseUp(_, x, y, _, _):
            return x.isFinite && y.isFinite
        case let .scroll(_, x, y, dx, dy, _, _):
            return x.isFinite && y.isFinite && dx.isFinite && dy.isFinite
        case .keyDown:
            return true
        }
    }

    private static func sampleDragWaypoints(
        startTime: Double,
        endTime: Double,
        startFocus: ZoomFocusPoint,
        endFocus: ZoomFocusPoint,
        samples: [NormalizedSample],
        config: ZoomPlannerConfig
    ) -> [FocusWaypoint] {
        var waypoints: [FocusWaypoint] = [
            FocusWaypoint(time: startTime, focus: startFocus, source: .drag),
        ]
        var lastRecordedTime = startTime
        var lastRecordedFocus = startFocus

        for sample in samples where sample.inside && sample.t > startTime && sample.t < endTime {
            if (sample.t - lastRecordedTime) >= dragWaypointIntervalSeconds,
               sample.focus.distance(to: lastRecordedFocus) >= config.keyframePanThreshold {
                waypoints.append(FocusWaypoint(time: sample.t, focus: sample.focus, source: .drag))
                lastRecordedTime = sample.t
                lastRecordedFocus = sample.focus
            }
        }

        if endFocus.distance(to: lastRecordedFocus) >= config.keyframePanThreshold || waypoints.count == 1 {
            waypoints.append(FocusWaypoint(time: endTime, focus: endFocus, source: .drag))
        }
        return waypoints
    }

    private static func extractScrollBursts(
        scrollPoints: [(t: Double, focus: ZoomFocusPoint, magnitude: Double)],
        config: ZoomPlannerConfig
    ) -> [AttentionTrigger] {
        guard let first = scrollPoints.first else { return [] }
        var triggers: [AttentionTrigger] = []

        var startTime = first.t
        var endTime = first.t
        var sumX = first.focus.x
        var sumY = first.focus.y
        var count = 1.0
        var totalMagnitude = first.magnitude

        func flush() {
            guard totalMagnitude >= config.scrollBurstMinMagnitude else { return }
            let centroid = ZoomFocusPoint(x: sumX / count, y: sumY / count).clampedUnit
            triggers.append(
                AttentionTrigger(
                    startTime: startTime,
                    endTime: endTime,
                    waypoints: [FocusWaypoint(time: startTime, focus: centroid, source: .scroll)],
                    source: .scroll,
                    canStartSession: true
                )
            )
        }

        for item in scrollPoints.dropFirst() {
            if (item.t - endTime) <= config.scrollBurstMaxGapSeconds {
                endTime = item.t
                sumX += item.focus.x
                sumY += item.focus.y
                count += 1.0
                totalMagnitude += item.magnitude
            } else {
                flush()
                startTime = item.t
                endTime = item.t
                sumX = item.focus.x
                sumY = item.focus.y
                count = 1.0
                totalMagnitude = item.magnitude
            }
        }
        flush()
        return triggers
    }

    private static func extractCursorDwells(
        samples: [NormalizedSample],
        pointerAnchors: [PointerAnchor],
        config: ZoomPlannerConfig
    ) -> [AttentionTrigger] {
        guard samples.count >= 2, config.dwellMinDurationSeconds > 0 else { return [] }

        struct CandidateDwell {
            let startTime: Double
            let endTime: Double
            let focus: ZoomFocusPoint
        }

        var candidates: [CandidateDwell] = []
        var anchor: ZoomFocusPoint?
        var peakSpeedSinceAnchor = 0.0
        var runStartIndex = 0
        var lookbackIndex = 0

        var dwellStartTime: Double?
        var dwellSumX = 0.0
        var dwellSumY = 0.0
        var dwellCount = 0.0
        var dwellEmitted = false

        var anchorCursor = 0

        for i in 0..<samples.count {
            let sample = samples[i]
            if !sample.inside {
                dwellStartTime = nil
                dwellEmitted = false
                peakSpeedSinceAnchor = 0.0
                anchor = nil
                runStartIndex = i + 1
                lookbackIndex = i + 1
                continue
            }

            if anchor == nil {
                anchor = sample.focus
                peakSpeedSinceAnchor = 0.0
                runStartIndex = i
                lookbackIndex = i
            }

            // Incorporate any discrete click/drag/scroll that already occurred at this location.
            while anchorCursor < pointerAnchors.count && pointerAnchors[anchorCursor].startTime <= sample.t {
                let discrete = pointerAnchors[anchorCursor]
                if sample.focus.distance(to: discrete.focus) <= config.dwellDedupeDistance {
                    anchor = discrete.focus
                    peakSpeedSinceAnchor = 0.0
                    if let currentStart = dwellStartTime,
                       !dwellEmitted,
                       discrete.startTime >= currentStart - 0.15 {
                        dwellStartTime = nil
                    }
                }
                anchorCursor += 1
            }

            // Compute smoothed speed over a short lookback window (~80 ms) within the current inside run.
            if lookbackIndex < runStartIndex {
                lookbackIndex = runStartIndex
            }
            while lookbackIndex + 1 < i && (sample.t - samples[lookbackIndex + 1].t) >= speedLookbackSeconds {
                lookbackIndex += 1
            }
            let speed: Double
            if i > runStartIndex {
                let refIndex = lookbackIndex < i ? lookbackIndex : (i - 1)
                let dt = sample.t - samples[refIndex].t
                speed = dt > 1e-4 ? samples[refIndex].focus.distance(to: sample.focus) / dt : 0.0
            } else {
                speed = 0.0
            }

            peakSpeedSinceAnchor = max(peakSpeedSinceAnchor, speed)

            if speed <= config.dwellMaxSpeed {
                if let startT = dwellStartTime {
                    let center = ZoomFocusPoint(x: dwellSumX / dwellCount, y: dwellSumY / dwellCount).clampedUnit
                    if sample.focus.distance(to: center) <= config.dwellRadius {
                        dwellSumX += sample.focus.x
                        dwellSumY += sample.focus.y
                        dwellCount += 1.0

                        if !dwellEmitted, (sample.t - startT) >= config.dwellMinDurationSeconds {
                            let settledCenter = ZoomFocusPoint(
                                x: dwellSumX / dwellCount,
                                y: dwellSumY / dwellCount
                            ).clampedUnit
                            let travelDist = anchor.map { settledCenter.distance(to: $0) } ?? 0.0
                            let travelledEnough = travelDist >= config.dwellMinTravelDistance

                            // A fresh approach must meet the full approach speed to filter slow drift;
                            // subsequent short steps between adjacent items in a local scan scale
                            // their required speed with step distance (e.g., 64 px nav steps).
                            let requiredApproachSpeed: Double
                            if let prev = candidates.last,
                               (startT - prev.startTime) <= config.dwellScanMaxGapSeconds,
                               settledCenter.distance(to: prev.focus) <= config.dwellScanMaxStepDistance {
                                let stepDist = settledCenter.distance(to: prev.focus)
                                let floorSpeed = max(config.dwellMaxSpeed * 1.15, 0.055)
                                requiredApproachSpeed = min(
                                    config.dwellMinApproachSpeed,
                                    max(floorSpeed, stepDist * 1.5)
                                )
                            } else {
                                requiredApproachSpeed = config.dwellMinApproachSpeed
                            }
                            let approachedPurposefully = peakSpeedSinceAnchor >= requiredApproachSpeed

                            let overlapsDiscreteAction = pointerAnchors.contains { discrete in
                                discrete.endTime >= startT - 0.15
                                    && discrete.startTime <= sample.t + 0.35
                                    && settledCenter.distance(to: discrete.focus) <= config.dwellDedupeDistance
                            }

                            if travelledEnough && approachedPurposefully && !overlapsDiscreteAction {
                                candidates.append(
                                    CandidateDwell(
                                        startTime: startT,
                                        endTime: sample.t,
                                        focus: settledCenter
                                    )
                                )
                                anchor = settledCenter
                                peakSpeedSinceAnchor = 0.0
                            }
                            dwellEmitted = true
                        }
                    } else {
                        // Drifted outside dwell radius while slow: start a fresh candidate window.
                        dwellStartTime = sample.t
                        dwellSumX = sample.focus.x
                        dwellSumY = sample.focus.y
                        dwellCount = 1.0
                        dwellEmitted = false
                    }
                } else {
                    dwellStartTime = sample.t
                    dwellSumX = sample.focus.x
                    dwellSumY = sample.focus.y
                    dwellCount = 1.0
                    dwellEmitted = false
                }
            } else {
                dwellStartTime = nil
                dwellEmitted = false
            }
        }

        guard !candidates.isEmpty else { return [] }

        // Confirm scanning clusters: ≥2 local dwells separated by <= dwellScanMaxGapSeconds
        // and <= dwellScanMaxStepDistance can initiate a zoom session; lone dwells cannot.
        var inScanCluster = [Bool](repeating: false, count: candidates.count)
        if candidates.count >= 2 {
            for i in 1..<candidates.count {
                let prev = candidates[i - 1]
                let curr = candidates[i]
                if (curr.startTime - prev.startTime) <= config.dwellScanMaxGapSeconds,
                   curr.focus.distance(to: prev.focus) <= config.dwellScanMaxStepDistance {
                    inScanCluster[i - 1] = true
                    inScanCluster[i] = true
                }
            }
        }

        return candidates.enumerated().map { idx, candidate in
            AttentionTrigger(
                startTime: candidate.startTime,
                endTime: candidate.endTime,
                waypoints: [FocusWaypoint(time: candidate.startTime, focus: candidate.focus, source: .dwell)],
                source: .dwell,
                canStartSession: inScanCluster[idx]
            )
        }
    }

    private static func extractTypingBursts(
        keyTimes: [Double],
        maxGap: Double
    ) -> [(start: Double, end: Double, count: Int)] {
        guard let first = keyTimes.first else { return [] }
        var bursts: [(start: Double, end: Double, count: Int)] = []
        var burstStart = first
        var burstEnd = first
        var burstCount = 1

        for t in keyTimes.dropFirst() {
            if t - burstEnd <= maxGap {
                burstEnd = t
                burstCount += 1
            } else {
                bursts.append((burstStart, burstEnd, burstCount))
                burstStart = t
                burstEnd = t
                burstCount = 1
            }
        }
        bursts.append((burstStart, burstEnd, burstCount))
        return bursts
    }

    /// #130: caret at a burst's first key: the latest logged up to `caretLookbackSeconds` before it, else the
    /// first logged during the burst.
    private static func caretFocus(
        forBurst burst: (start: Double, end: Double),
        carets: [(t: Double, focus: ZoomFocusPoint)]
    ) -> ZoomFocusPoint? {
        carets.last { $0.t <= burst.start && $0.t >= burst.start - caretLookbackSeconds }?.focus
            ?? carets.first { $0.t > burst.start && $0.t <= burst.end }?.focus
    }

    private static func resolveTypingFocus(
        at time: Double,
        clicks: [(t: Double, focus: ZoomFocusPoint)],
        samples: [NormalizedSample],
        lookbackSeconds: Double
    ) -> ZoomFocusPoint {
        if let recentClick = clicks.last(where: { $0.t <= time && (time - $0.t) <= lookbackSeconds }) {
            return recentClick.focus
        }
        if let recentSample = samples.last(where: { $0.t <= time && $0.inside }) {
            return recentSample.focus
        }
        if let firstInside = samples.first(where: { $0.inside }) {
            return firstInside.focus
        }
        return .center
    }

    // MARK: - Stage 2: Session Grouping

    private static func isWithinViewport(
        _ point: ZoomFocusPoint,
        of reference: ZoomFocusPoint,
        zoom: Double
    ) -> Bool {
        let safeZoom = max(1.0, zoom)
        return reference.distance(to: point) <= (0.5 / safeZoom)
    }

    private static func isExplicitKeepAlive(_ source: ZoomSegment.Source) -> Bool {
        source == .click || source == .typing
    }

    private static func buildSessions(
        triggers: [AttentionTrigger],
        duration: Double,
        config: ZoomPlannerConfig
    ) -> [MutableSession] {
        var sessions: [MutableSession] = []
        let maxDuration = max(config.minSegmentDurationSeconds, config.maxSessionDurationSeconds)

        for trigger in triggers {
            let defaultTailHold = switch trigger.source {
            case .dwell: config.dwellIdleZoomOutSeconds
            case .typing: max(config.idleZoomOutSeconds, typingIdleZoomOutSeconds)
            default: config.idleZoomOutSeconds
            }
            let tailHold = min(defaultTailHold, trigger.tailHoldCap ?? defaultTailHold)
            let candidateStart = max(0.0, trigger.startTime - config.leadInSeconds)
            let candidateEnd = min(duration, trigger.endTime + tailHold)

            if !trigger.canStartSession {
                // Lone dwell: only attach to an already-active session if within the current viewport and cap.
                if var last = sessions.last,
                   trigger.startTime <= last.endTime,
                   (trigger.endTime - last.startTime) < maxDuration,
                   isWithinViewport(trigger.focus, of: last.latestFocus, zoom: config.zoomLevel) {
                    last.lastActivityTime = max(last.lastActivityTime, trigger.endTime)
                    let cappedEnd = min(candidateEnd, last.startTime + maxDuration)
                    last.endTime = max(last.endTime, cappedEnd)
                    last.waypoints.append(contentsOf: trigger.waypoints)
                    last.primarySource = preferredSource(last.primarySource, trigger.source)
                    sessions[sessions.count - 1] = last
                }
                continue
            }

            if var last = sessions.last {
                let timeGap = trigger.startTime - last.lastActivityTime
                let withinViewport = isWithinViewport(trigger.focus, of: last.latestFocus, zoom: config.zoomLevel)
                let exceededCap = (trigger.startTime - last.startTime) >= maxDuration
                let explicitKeepAlive = isExplicitKeepAlive(trigger.source)
                let capAllowsMerge = !exceededCap || (explicitKeepAlive && withinViewport)
                let dwellSpatialAllows = (trigger.source != .dwell) || withinViewport

                if timeGap <= config.sessionGapSeconds && capAllowsMerge && dwellSpatialAllows {
                    last.lastActivityTime = max(last.lastActivityTime, trigger.endTime)
                    let nextEnd = explicitKeepAlive
                        ? candidateEnd
                        : min(candidateEnd, last.startTime + maxDuration)
                    // #129: a full-screen change zooms out after it settles, even if earlier actions held longer.
                    last.endTime = trigger.endsSession ? max(nextEnd, last.lastActivityTime) : max(last.endTime, nextEnd)
                    // Keep typing bursts anchored to an existing pointer focus unless the session is pure typing.
                    if trigger.source != .typing || last.primarySource == .typing {
                        last.waypoints.append(contentsOf: trigger.waypoints)
                    }
                    last.primarySource = preferredSource(last.primarySource, trigger.source)
                    sessions[sessions.count - 1] = last
                    continue
                }
            }

            guard trigger.opensSession else { continue }
            sessions.append(
                MutableSession(
                    startTime: candidateStart,
                    lastActivityTime: trigger.endTime,
                    endTime: candidateEnd,
                    waypoints: trigger.waypoints,
                    primarySource: trigger.source
                )
            )
        }

        return sessions
    }

    // MARK: - Stage 3: Anti-Pump Bridging (Clicks Only)

    private static func sameAreaAntiPumpGap(for config: ZoomPlannerConfig) -> Double {
        let minGap = otherAreaAntiPumpGap(for: config)
        guard minGap > 0 else { return 0.0 }
        return max(minGap, config.sessionGapSeconds + 0.2)
    }

    /// Session gap that still leaves `minFullFrameSeconds` of full frame once the zoom-out move and
    /// the next session's predictive zoom-in move are taken out.
    private static func otherAreaAntiPumpGap(for config: ZoomPlannerConfig) -> Double {
        let minGap = max(0.0, config.antiPumpMinGapSeconds)
        guard minGap > 0 else { return 0.0 }
        return max(minGap, minFullFrameSeconds + ZoomCameraTimeline.maxZoomOutTransitionDuration + ZoomCameraTimeline.maxTransitionDuration)
    }

    private static func bridgePumpingSessions(
        _ sessions: [MutableSession],
        config: ZoomPlannerConfig
    ) -> [MutableSession] {
        guard sessions.count > 1 else { return sessions }
        let minGap = otherAreaAntiPumpGap(for: config)
        let sameAreaMinGap = sameAreaAntiPumpGap(for: config)
        let maxDuration = max(config.minSegmentDurationSeconds, config.maxSessionDurationSeconds)

        var bridged: [MutableSession] = [sessions[0]]
        bridged.reserveCapacity(sessions.count)

        for nextSession in sessions.dropFirst() {
            var next = nextSession
            var last = bridged[bridged.count - 1]
            let gap = next.startTime - last.endTime
            let withinViewport = isWithinViewport(next.firstFocus, of: last.latestFocus, zoom: config.zoomLevel)
            let effectiveMinGap = withinViewport ? sameAreaMinGap : minGap
            if gap >= effectiveMinGap - 1e-6 {
                bridged.append(next)
                continue
            }

            let mergedDuration = next.endTime - last.startTime
            let withinCap = mergedDuration <= maxDuration
                || (isExplicitKeepAlive(next.primarySource) && withinViewport)

            // Too close to zoom out and back in with ~1 s of full frame in between: plan one session so
            // the shot planner times the pan (or a wide shot) against the clicks (#127).
            let canTrimTail = gap > 0.02 && next.startTime - effectiveMinGap - 1e-4 >= max(
                last.startTime + config.minSegmentDurationSeconds,
                last.lastActivityTime + minTrimmedTailSeconds
            )
            if withinCap && (withinViewport || !canTrimTail) {
                last.lastActivityTime = max(last.lastActivityTime, next.lastActivityTime)
                last.endTime = max(last.endTime, next.endTime)
                last.waypoints.append(contentsOf: next.waypoints)
                last.primarySource = preferredSource(last.primarySource, next.primarySource)
                bridged[bridged.count - 1] = last
            } else if gap > 0.02 {
                // Next focus is outside the current viewport (or exceeds the session cap):
                // never bridge across the screen. Instead, trim the preceding idle tail when
                // possible so the unzoomed pause reaches `effectiveMinGap` cleanly without pumping.
                let desiredEnd = next.startTime - effectiveMinGap - 1e-4
                let minAllowedEnd = max(
                    last.startTime + config.minSegmentDurationSeconds,
                    last.lastActivityTime + minTrimmedTailSeconds
                )
                if desiredEnd >= minAllowedEnd {
                    last.endTime = min(last.endTime, desiredEnd)
                    bridged[bridged.count - 1] = last
                    bridged.append(next)
                } else {
                    // Not enough idle tail to complete a full zoom-out + rest before `next`:
                    // meet back-to-back so the camera pans cleanly without a jarring zoom-out flicker.
                    // Meet one move earlier so the pan into `next` can still land before its first action.
                    let meet = max(
                        last.lastActivityTime + minTrimmedTailSeconds,
                        next.startTime - ZoomCameraTimeline.maxTransitionDuration
                    )
                    if meet < next.startTime {
                        next.startTime = meet
                    }
                    last.endTime = next.startTime
                    bridged[bridged.count - 1] = last
                    bridged.append(next)
                }
            } else {
                // Already overlapping or touching: keep separate (back-to-back pan).
                bridged.append(next)
            }
        }

        return bridged
    }

    // MARK: - Shared Shot Geometry & Snapping

    private static func fitBoundingBox(
        minX: Double,
        maxX: Double,
        minY: Double,
        maxY: Double,
        zoom: Double,
        margin: Double
    ) -> FitResult {
        let safeZoom = max(1.0, zoom)
        let span = 1.0 / safeZoom
        let pad = span * margin

        let reqLeft = max(0.0, minX - pad)
        let reqRight = min(1.0, maxX + pad)
        let reqTop = max(0.0, minY - pad)
        let reqBottom = min(1.0, maxY + pad)

        let xMin = max(0.0, reqRight - span)
        let xMax = min(1.0 - span, reqLeft)
        let yMin = max(0.0, reqBottom - span)
        let yMax = min(1.0 - span, reqTop)

        let fits = (xMin <= xMax + 1e-6) && (yMin <= yMax + 1e-6)
        let desiredOriginX = (minX + maxX) * 0.5 - span * 0.5
        let desiredOriginY = (minY + maxY) * 0.5 - span * 0.5

        let originX: Double
        let originY: Double
        if fits {
            let safeXMin = min(xMin, xMax)
            let safeXMax = max(xMin, xMax)
            let safeYMin = min(yMin, yMax)
            let safeYMax = max(yMin, yMax)
            originX = min(max(desiredOriginX, safeXMin), safeXMax)
            originY = min(max(desiredOriginY, safeYMin), safeYMax)
        } else {
            originX = min(max(desiredOriginX, 0.0), 1.0 - span)
            originY = min(max(desiredOriginY, 0.0), 1.0 - span)
        }

        let center = ZoomFocusPoint(
            x: originX + span * 0.5,
            y: originY + span * 0.5
        ).clamped(forZoomLevel: safeZoom)
        return FitResult(fits: fits, center: center)
    }

    private static func fitPoints(
        _ points: [ZoomFocusPoint],
        zoom: Double,
        margin: Double
    ) -> FitResult {
        guard let first = points.first else {
            return FitResult(fits: true, center: ZoomFocusPoint.center.clamped(forZoomLevel: zoom))
        }
        var minX = first.clampedUnit.x
        var maxX = minX
        var minY = first.clampedUnit.y
        var maxY = minY
        for pt in points.dropFirst() {
            let c = pt.clampedUnit
            minX = min(minX, c.x)
            maxX = max(maxX, c.x)
            minY = min(minY, c.y)
            maxY = max(maxY, c.y)
        }
        return fitBoundingBox(minX: minX, maxX: maxX, minY: minY, maxY: maxY, zoom: zoom, margin: margin)
    }

    private static func isPointInsideShot(
        _ point: ZoomFocusPoint,
        center: ZoomFocusPoint,
        zoom: Double,
        margin: Double
    ) -> Bool {
        isPoint(point, insideRect: CameraRect.clamped(centerX: center.x, centerY: center.y, zoom: zoom), margin: margin)
    }

    private static func isPoint(_ point: ZoomFocusPoint, insideRect rect: CameraRect, margin: Double) -> Bool {
        let pt = point.clampedUnit
        let padX = rect.width * margin
        let padY = rect.height * margin
        let reqLeft = max(0.0, pt.x - padX)
        let reqRight = min(1.0, pt.x + padX)
        let reqTop = max(0.0, pt.y - padY)
        let reqBottom = min(1.0, pt.y + padY)
        let leftTol = reqLeft == 0.0 ? 0.005 : 1e-6
        let rightTol = reqRight == 1.0 ? 0.005 : 1e-6
        let topTol = reqTop == 0.0 ? 0.005 : 1e-6
        let bottomTol = reqBottom == 1.0 ? 0.005 : 1e-6
        return rect.x <= reqLeft + leftTol
            && (rect.x + rect.width) >= reqRight - rightTol
            && rect.y <= reqTop + topTol
            && (rect.y + rect.height) >= reqBottom - bottomTol
    }

    private static func relativeZoomFactor(for targetZoom: Double, segmentZoom: Double) -> Double? {
        guard segmentZoom > 1.0, segmentZoom - targetZoom >= 0.01 else { return nil }
        // Floor to 5 decimal places so `segmentZoom * factor` never drifts above `targetZoom`
        // (e.g. `1.4 / 1.8` stays `<= 1.4000`).
        let raw = targetZoom / segmentZoom
        let floored = floor(raw * 100_000.0) / 100_000.0
        return min(max(floored, 0.1), 1.0)
    }

    // MARK: - Stage 4: Shot Planning & Segment Emission (Clicks Only)

    private static func emitSegments(
        from sessions: [MutableSession],
        samples: [NormalizedSample],
        duration: Double,
        config: ZoomPlannerConfig,
        carets: [(t: Double, focus: ZoomFocusPoint)]
    ) -> [ZoomSegment] {
        var segments: [ZoomSegment] = []
        segments.reserveCapacity(sessions.count)

        let palette = ZoomPalette(config: config)
        let outroCap = duration - outroZoomOutMarginSeconds
        var prevSegmentLastSettle = -Double.infinity
        /// Last action time of each emitted segment (keyframe times only mark cuts, not actions).
        var segmentLastActivity: [Double] = []

        for (sessionIndex, session) in sessions.enumerated() {
            let nextSessionStart = sessionIndex + 1 < sessions.count ? sessions[sessionIndex + 1].startTime : Double.infinity
            let minStart = segments.last?.endTime ?? 0.0
            let baseStart = min(max(session.startTime, minStart), duration)
            var end = min(max(session.endTime, baseStart), duration)
            if end > outroCap {
                // Trim excess trailing idle hold near EOF so the camera finishes zooming out
                // cleanly to full frame before the recording ends.
                let minAllowedEnd = max(
                    baseStart + config.minSegmentDurationSeconds,
                    session.lastActivityTime + minTrimmedTailSeconds
                )
                end = min(end, max(minAllowedEnd, outroCap))
            }

            // Judge micro-segments by the action-anchored start, not the predictive lead-in, so a
            // click right before EOF is still dropped instead of flickering in and out.
            guard (end - baseStart) >= config.minSegmentDurationSeconds else { continue }

            let prevSegment = segments.last
            let isAdjacentToPrev = prevSegment.map { (baseStart - $0.endTime) <= 0.02 } ?? false
            let entryFromCenter = isAdjacentToPrev
                ? (prevSegment?.focus(at: prevSegment?.endTime ?? 0.0) ?? .center)
                : .center
            let entryFromZoom = isAdjacentToPrev
                ? (prevSegment?.targetZoomLevel(at: prevSegment?.endTime ?? 0.0) ?? 1.0)
                : 1.0

            var shots = planClicksShots(
                waypoints: session.waypoints,
                palette: palette,
                previousSessionZoom: isAdjacentToPrev ? entryFromZoom : nil,
                config: config
            )
            guard !shots.isEmpty else { continue }

            // Predictively time Shot 0 so the transition finishes `config.leadInSeconds` (~0.15–0.18 s)
            // before the first action in the session.
            let firstActionTime = shots[0].actionStartTime
            let entryDuration = ZoomCameraTimeline.transitionDuration(
                fromCenter: entryFromCenter,
                fromZoom: entryFromZoom,
                toCenter: shots[0].center,
                toZoom: shots[0].zoom
            )
            let settleLead = max(0.0, config.leadInSeconds)
            let desiredStart: Double
            if isAdjacentToPrev {
                let earliestAfterPrev = prevSegmentLastSettle + minShotStillnessSeconds
                desiredStart = max(minStart, max(earliestAfterPrev, firstActionTime - entryDuration - settleLead))
                // For adjacent segments, keep the segment starting at `minStart` (seamless seam)
                // and put any pan cut at `desiredStart` inside the segment.
            } else {
                desiredStart = max(minStart, max(0.0, firstActionTime - entryDuration - settleLead))
            }

            let adjustedStart: Double
            if isAdjacentToPrev {
                adjustedStart = minStart
                // If adjacent segment starts with the same pose as previous segment, carry it seamlessly;
                // otherwise place the cut at `desiredStart` (anchored inside the segment).
                if shots[0].zoom == entryFromZoom
                    && shots[0].center.distance(to: entryFromCenter) < minPurePanDistance {
                    shots[0].center = entryFromCenter
                    shots[0].cutTime = adjustedStart
                } else {
                    let cutT = min(end - 0.1, max(adjustedStart, desiredStart))
                    if cutT > adjustedStart + 0.02 {
                        let holdShot = ClickShot(
                            actionStartTime: adjustedStart,
                            actionEndTime: adjustedStart,
                            points: [entryFromCenter],
                            hasDrag: false,
                            zoom: entryFromZoom,
                            center: entryFromCenter,
                            cutTime: adjustedStart
                        )
                        shots[0].cutTime = cutT
                        shots.insert(holdShot, at: 0)
                    } else {
                        shots[0].cutTime = adjustedStart
                    }
                }
            } else {
                adjustedStart = min(baseStart, desiredStart)
                shots[0].cutTime = adjustedStart
            }

            // If predictive lead-in pulled `adjustedStart` earlier, preserve the anti-pump gap
            // against the previously emitted segment.
            if !isAdjacentToPrev && adjustedStart < baseStart - 1e-6, let prevIndex = segments.indices.last {
                var prev = segments[prevIndex]
                let prevFocus = prev.focus(at: prev.endTime)
                let nextFocus = shots[0].center
                let sameArea = isWithinViewport(nextFocus, of: prevFocus, zoom: config.zoomLevel)
                // The gap must also hold the previous segment's zoom-out (slower than a zoom-in) plus shot stillness.
                let zoomOutDuration = ZoomCameraTimeline.transitionDuration(
                    fromCenter: prevFocus,
                    fromZoom: prev.targetZoomLevel(at: prev.endTime),
                    toCenter: .center,
                    toZoom: 1.0
                )
                // `adjustedStart` already includes the zoom-in move, so only the zoom-out and ~1 s of full
                // frame must fit here (`otherAreaAntiPumpGap` budgets both moves for session gaps).
                let requiredGap = max(
                    sameArea ? sameAreaAntiPumpGap(for: config) : max(0.0, config.antiPumpMinGapSeconds),
                    zoomOutDuration + minShotStillnessSeconds
                )
                let currentGap = adjustedStart - prev.endTime
                if currentGap > 0.02 && currentGap < requiredGap - 1e-6 {
                    let desiredPrevEnd = adjustedStart - requiredGap - 1e-4
                    let prevLastActivity = segmentLastActivity[prevIndex]
                    let minPrevEnd = max(
                        prev.startTime + config.minSegmentDurationSeconds,
                        prevLastActivity + minTrimmedTailSeconds
                    )
                    let updatedEnd = desiredPrevEnd >= minPrevEnd ? min(prev.endTime, desiredPrevEnd) : adjustedStart
                    let updatedKeyframes = prev.focusKeyframes.filter { $0.time <= updatedEnd + 1e-6 }
                    let updatedID = deterministicUUID(
                        index: prevIndex,
                        startTime: prev.startTime,
                        endTime: updatedEnd,
                        zoomLevel: prev.zoomLevel,
                        focus: prev.focus,
                        keyframes: updatedKeyframes
                    )
                    prev = ZoomSegment(
                        id: updatedID,
                        startTime: prev.startTime,
                        endTime: updatedEnd,
                        zoomLevel: prev.zoomLevel,
                        focus: prev.focus,
                        focusKeyframes: updatedKeyframes,
                        source: prev.source
                    )
                    segments[prevIndex] = prev
                }
            }

            guard (end - adjustedStart) >= config.minSegmentDurationSeconds else {
                continue
            }

            // Schedule cut times for subsequent shots predictively while enforcing >= 1.0 s stillness.
            var scheduled: [ClickShot] = [shots[0]]
            var prevSettle: Double
            if isAdjacentToPrev && shots[0].zoom == entryFromZoom && shots[0].center.distance(to: entryFromCenter) < 1e-4 {
                prevSettle = prevSegmentLastSettle
            } else {
                prevSettle = shots[0].cutTime + entryDuration
            }

            for idx in 1..<shots.count {
                var shot = shots[idx]
                let prev = scheduled[scheduled.count - 1]
                // Drop micro-pan cuts that would produce sub-0.35 s moves.
                if abs(shot.zoom - prev.zoom) < 1e-6 && shot.center.distance(to: prev.center) < minPurePanDistance {
                    scheduled[scheduled.count - 1].actionEndTime = max(prev.actionEndTime, shot.actionEndTime)
                    continue
                }
                let moveDuration = ZoomCameraTimeline.transitionDuration(
                    fromCenter: prev.center,
                    fromZoom: prev.zoom,
                    toCenter: shot.center,
                    toZoom: shot.zoom
                )
                let desiredCut = shot.actionStartTime - moveDuration - settleLead
                let earliestCut = prevSettle + minShotStillnessSeconds
                let cutTime = min(max(earliestCut, desiredCut), max(adjustedStart, end - 0.05))
                guard cutTime > prev.cutTime + 1e-4,
                      cutTime + moveDuration + minEndHoldSeconds <= end else {
                    scheduled[scheduled.count - 1].actionEndTime = max(prev.actionEndTime, shot.actionEndTime)
                    continue
                }
                shot.cutTime = cutTime
                scheduled.append(shot)
                prevSettle = cutTime + moveDuration
            }

            scheduled = keepCursorInFrame(
                scheduled,
                samples: samples,
                segmentEnd: end,
                firstShotSettle: scheduled[0].cutTime + entryDuration,
                sessionLastActivity: session.lastActivityTime,
                palette: palette,
                carets: carets
            )
            let earlyEnd = zoomOutWhenCursorLeaves(
                scheduled,
                samples: samples,
                lastActivityTime: session.lastActivityTime,
                segmentStart: adjustedStart,
                segmentEnd: end,
                config: config,
                carets: carets
            )
            // Only zoom out early when it cannot pump against the next session.
            if nextSessionStart - earlyEnd >= otherAreaAntiPumpGap(for: config) {
                end = earlyEnd
            }

            let sessionZoom = max(palette.wideZoom, min(palette.userZoom, scheduled.map(\.zoom).max() ?? palette.userZoom))
            let keyframes: [ZoomFocusKeyframe]
            if scheduled.count <= 1 && abs(scheduled[0].zoom - sessionZoom) < 0.01 {
                keyframes = []
            } else {
                keyframes = scheduled.map { shot in
                    ZoomFocusKeyframe(
                        time: shot.cutTime,
                        focus: shot.center,
                        zoomFactor: relativeZoomFactor(for: shot.zoom, segmentZoom: sessionZoom),
                        isPanEaseOut: false
                    )
                }
            }

            let primaryFocus = scheduled[0].center.clamped(forZoomLevel: scheduled[0].zoom)
            let id = deterministicUUID(
                index: segments.count,
                startTime: adjustedStart,
                endTime: end,
                zoomLevel: sessionZoom,
                focus: primaryFocus,
                keyframes: keyframes
            )

            segments.append(
                ZoomSegment(
                    id: id,
                    startTime: adjustedStart,
                    endTime: end,
                    zoomLevel: sessionZoom,
                    focus: primaryFocus,
                    focusKeyframes: keyframes,
                    source: session.primarySource
                )
            )
            prevSegmentLastSettle = prevSettle
            segmentLastActivity.append(session.lastActivityTime)
        }

        return segments
    }

    /// Clicks only (#127): once the session's actions are done, zoom out as soon as the cursor leaves
    /// the held shot instead of holding an empty frame for the rest of the idle tail.
    private static func zoomOutWhenCursorLeaves(
        _ shots: [ClickShot],
        samples: [NormalizedSample],
        lastActivityTime: Double,
        segmentStart: Double,
        segmentEnd: Double,
        config: ZoomPlannerConfig,
        carets: [(t: Double, focus: ZoomFocusPoint)]
    ) -> Double {
        guard let last = shots.last else { return segmentEnd }
        var settle = last.cutTime
        if shots.count >= 2 {
            let prev = shots[shots.count - 2]
            settle += ZoomCameraTimeline.transitionDuration(
                fromCenter: prev.center,
                fromZoom: prev.zoom,
                toCenter: last.center,
                toZoom: last.zoom
            )
        }
        var earliestEnd = max(
            segmentStart + config.minSegmentDurationSeconds,
            lastActivityTime + cursorLeftMinHoldSeconds,
            settle + minShotStillnessSeconds
        )
        let rect = CameraRect.clamped(centerX: last.center.x, centerY: last.center.y, zoom: last.zoom)
        // #130/#140: typed text the logged caret shows in the shot keeps it for the typing hold.
        if let lastCaret = carets.last(where: { $0.t >= settle && $0.t < segmentEnd && isPoint($0.focus, insideRect: rect, margin: 0.0) }) {
            earliestEnd = max(earliestEnd, lastCaret.t + typingIdleZoomOutSeconds)
        }
        guard earliestEnd < segmentEnd else { return segmentEnd }
        // The cursor must stay out for `cursorLeftConfirmSeconds` in a row: a brief graze does not end the shot.
        var outsideSince: Double?
        let firstIndex = samples.firstIndex { $0.t >= settle } ?? samples.count
        for sample in samples[firstIndex...] {
            if sample.t >= segmentEnd { break }
            guard sample.inside, !isPoint(sample.focus, insideRect: rect, margin: 0.0) else {
                outsideSince = nil
                continue
            }
            let since = outsideSince ?? sample.t
            outsideSince = since
            if sample.t >= earliestEnd && sample.t - since >= cursorLeftConfirmSeconds {
                return min(segmentEnd, sample.t)
            }
        }
        return segmentEnd
    }

    /// Clicks only (#127): when the cursor stays outside the held shot for `cursorLostReframeSeconds`,
    /// cut to a wider (wide palette level) shot that still holds the shot's actions plus the cursor,
    /// or re-frame on the cursor once the session's actions (typing included) are done. While the user
    /// is still acting, the camera only widens when the shot and the cursor both fit. A cut is only
    /// added when it keeps ≥ 1 s stillness to its neighbours and settles before the segment ends.
    private static func keepCursorInFrame(
        _ shots: [ClickShot],
        samples: [NormalizedSample],
        segmentEnd: Double,
        firstShotSettle: Double,
        sessionLastActivity: Double,
        palette: ZoomPalette,
        carets: [(t: Double, focus: ZoomFocusPoint)]
    ) -> [ClickShot] {
        guard let firstShot = shots.first, !samples.isEmpty else { return shots }
        var result = shots
        var active = 0
        var activeSettle = firstShotSettle
        var outsideSince: Double?
        let firstIndex = samples.firstIndex { $0.t >= firstShot.cutTime } ?? samples.count

        for sample in samples[firstIndex...] {
            if sample.t >= segmentEnd { break }
            while active + 1 < result.count && result[active + 1].cutTime <= sample.t {
                activeSettle = result[active + 1].cutTime + ZoomCameraTimeline.transitionDuration(
                    fromCenter: result[active].center,
                    fromZoom: result[active].zoom,
                    toCenter: result[active + 1].center,
                    toZoom: result[active + 1].zoom
                )
                active += 1
                outsideSince = nil
            }
            let shot = result[active]
            let rect = CameraRect.clamped(centerX: shot.center.x, centerY: shot.center.y, zoom: shot.zoom)
            guard sample.inside, !isPoint(sample.focus, insideRect: rect, margin: 0.0) else {
                outsideSince = nil
                continue
            }
            let since = outsideSince ?? sample.t
            outsideSince = since
            guard sample.t - since >= cursorLostReframeSeconds,
                  sample.t >= activeSettle + minShotStillnessSeconds else { continue }

            let next = active + 1 < result.count ? result[active + 1] : nil
            // The cursor already waits in the next shot: cut to it now instead of holding an empty frame.
            if let next, sample.t > shot.actionEndTime, next.cutTime > sample.t,
               isPointInsideShot(sample.focus, center: next.center, zoom: next.zoom, margin: 0.0) {
                result[active + 1].cutTime = sample.t
                continue
            }
            var zoom = shot.zoom - palette.wideZoom >= minIntraSessionZoomDelta - 1e-6 ? palette.wideZoom : shot.zoom
            if let next, abs(next.zoom - zoom) > 1e-6, abs(next.zoom - zoom) < minIntraSessionZoomDelta - 1e-6 {
                zoom = shot.zoom
            }
            // Keys are not waypoints: typing after the shot's last click still counts as activity.
            let actionsDone = sample.t > max(shot.actionEndTime, sessionLastActivity)
            let withCursor = shot.points + [sample.focus]
            let wideFit = fitPoints(withCursor, zoom: zoom, margin: shotSafeMargin)
            let points: [ZoomFocusPoint]
            let center: ZoomFocusPoint
            if wideFit.fits {
                points = withCursor
                center = wideFit.center
            } else if actionsDone && !carets.contains(where: {
                // #130/#140: a caret logged in the shot within the typing hold keeps the typed text framed
                // instead of re-framing on an idle pointer parked elsewhere.
                $0.t <= sample.t && sample.t - $0.t <= typingIdleZoomOutSeconds && isPoint($0.focus, insideRect: rect, margin: 0.0)
            }) {
                points = [sample.focus]
                center = fitPoints(points, zoom: zoom, margin: shotSafeMargin).center
            } else {
                continue
            }
            let move = ZoomCameraTimeline.transitionDuration(
                fromCenter: shot.center,
                fromZoom: shot.zoom,
                toCenter: center,
                toZoom: zoom
            )
            guard sample.t + move + minShotStillnessSeconds <= segmentEnd,
                  next.map({ sample.t + move + minShotStillnessSeconds <= $0.cutTime }) ?? true else { continue }

            result.insert(
                ClickShot(
                    actionStartTime: sample.t,
                    actionEndTime: max(sample.t, actionsDone ? sample.t : shot.actionEndTime),
                    points: points,
                    hasDrag: false,
                    zoom: zoom,
                    center: center,
                    cutTime: sample.t
                ),
                at: active + 1
            )
            active += 1
            activeSettle = sample.t + move
            outsideSince = nil
        }
        return result
    }

    private static func planClicksShots(
        waypoints: [FocusWaypoint],
        palette: ZoomPalette,
        previousSessionZoom: Double?,
        config: ZoomPlannerConfig
    ) -> [ClickShot] {
        guard !waypoints.isEmpty else { return [] }

        let sorted = waypoints.sorted { $0.time < $1.time }

        // 1. Greedily group consecutive waypoints that fit inside one `userZoom` shot (inner 80% safe area).
        var shots: [ClickShot] = []
        for wp in sorted {
            let pt = wp.focus.clampedUnit
            let isDrag = wp.source == .drag
            if var last = shots.last {
                var candidatePoints = last.points
                candidatePoints.append(pt)
                let fit = fitPoints(candidatePoints, zoom: palette.userZoom, margin: shotSafeMargin)
                if fit.fits {
                    last.actionEndTime = max(last.actionEndTime, wp.time)
                    last.points = candidatePoints
                    last.hasDrag = last.hasDrag || isDrag
                    last.center = fit.center
                    shots[shots.count - 1] = last
                    continue
                }
            }
            let fit = fitPoints([pt], zoom: palette.userZoom, margin: shotSafeMargin)
            shots.append(
                ClickShot(
                    actionStartTime: wp.time,
                    actionEndTime: wp.time,
                    points: [pt],
                    hasDrag: isDrag,
                    zoom: palette.userZoom,
                    center: fit.center,
                    cutTime: wp.time
                )
            )
        }

        // 2. Short-shot merging & rapid cross-screen overview backoff.
        // If two consecutive shots would be shorter than ~1.2 s (or too close to maintain >= 1.0 s stillness),
        // merge them into one wider snapped shot if possible; if even wideZoom (1.25x) can't contain both,
        // keep them split at wideZoom so panning stays calm.
        var merged: [ClickShot] = []
        for next in shots {
            guard var prev = merged.last else {
                merged.append(next)
                continue
            }
            let gap = next.actionStartTime - prev.actionEndTime
            let startGap = next.actionStartTime - prev.actionStartTime
            let moveDur = ZoomCameraTimeline.transitionDuration(
                fromCenter: prev.center,
                fromZoom: prev.zoom,
                toCenter: next.center,
                toZoom: next.zoom
            )
            let tooShort = gap < minShotLengthSeconds || startGap < (minShotStillnessSeconds + moveDur)
            let combinedPoints = prev.points + next.points
            let wideFit = fitPoints(combinedPoints, zoom: palette.wideZoom, margin: shotSafeMargin)

            if tooShort {
                // Prefer merging into the tightest snapped level that holds both shots cleanly.
                // Exception: keep distinct drag endpoint shots when a single drag spans wide across the screen.
                var mergedAtZoom: (zoom: Double, center: ZoomFocusPoint)?
                if !(prev.hasDrag && next.hasDrag && merged.count == 1) {
                    for candidateZoom in palette.allLevelsDescending {
                        let fit = fitPoints(combinedPoints, zoom: candidateZoom, margin: shotSafeMargin)
                        if fit.fits {
                            mergedAtZoom = (candidateZoom, fit.center)
                            break
                        }
                    }
                }
                if let result = mergedAtZoom {
                    prev.actionEndTime = max(prev.actionEndTime, next.actionEndTime)
                    prev.points = combinedPoints
                    prev.hasDrag = prev.hasDrag || next.hasDrag
                    prev.zoom = min(prev.zoom, result.zoom)
                    prev.center = fitPoints(prev.points, zoom: prev.zoom, margin: shotSafeMargin).center
                    merged[merged.count - 1] = prev
                    continue
                } else if !wideFit.fits {
                    prev.zoom = min(prev.zoom, palette.wideZoom)
                    prev.center = fitPoints(prev.points, zoom: prev.zoom, margin: shotSafeMargin).center
                    merged[merged.count - 1] = prev
                    var widenedNext = next
                    widenedNext.zoom = min(widenedNext.zoom, palette.wideZoom)
                    widenedNext.center = fitPoints(widenedNext.points, zoom: widenedNext.zoom, margin: shotSafeMargin).center
                    merged.append(widenedNext)
                    continue
                }
            } else if gap <= rapidWideJumpGapSeconds && !wideFit.fits && !(prev.hasDrag && next.hasDrag) {
                // Opposite-corner actions <= 1.85 s apart cannot pan at userZoom with >= 1.0 s stillness;
                // step both shots to wideZoom overview.
                prev.zoom = min(prev.zoom, palette.wideZoom)
                prev.center = fitPoints(prev.points, zoom: prev.zoom, margin: shotSafeMargin).center
                merged[merged.count - 1] = prev
                var widenedNext = next
                widenedNext.zoom = min(widenedNext.zoom, palette.wideZoom)
                widenedNext.center = fitPoints(widenedNext.points, zoom: widenedNext.zoom, margin: shotSafeMargin).center
                merged.append(widenedNext)
                continue
            }

            merged.append(next)
        }

        // 3. Enforce >= 0.30x intra-session zoom hysteresis and re-merge shots that now fit together.
        var changed = true
        var pass = 0
        while changed && pass < 8 {
            changed = false
            pass += 1

            if let prevSessionZoom = previousSessionZoom, !merged.isEmpty {
                let delta = abs(merged[0].zoom - prevSessionZoom)
                if delta > 1e-6 && delta < minIntraSessionZoomDelta - 1e-6 {
                    merged[0].zoom = prevSessionZoom
                    merged[0].center = fitPoints(merged[0].points, zoom: prevSessionZoom, margin: shotSafeMargin).center
                    changed = true
                }
            }

            if merged.count > 1 {
                for i in 1..<merged.count {
                    let dz = abs(merged[i].zoom - merged[i - 1].zoom)
                    if dz > 1e-6 && dz < minIntraSessionZoomDelta - 1e-6 {
                        let lower = min(merged[i - 1].zoom, merged[i].zoom)
                        merged[i - 1].zoom = lower
                        merged[i].zoom = lower
                        changed = true
                    }
                }
            }

            for i in merged.indices {
                merged[i].center = fitPoints(merged[i].points, zoom: merged[i].zoom, margin: shotSafeMargin).center
            }

            var compacted: [ClickShot] = []
            for shot in merged {
                if var last = compacted.last, abs(last.zoom - shot.zoom) < 1e-6 {
                    let combined = last.points + shot.points
                    let fit = fitPoints(combined, zoom: last.zoom, margin: shotSafeMargin)
                    let redundantPan = last.center.distance(to: shot.center) < minPurePanDistance
                    if (fit.fits && !(last.hasDrag && shot.hasDrag && compacted.count == 1)) || redundantPan {
                        last.actionEndTime = max(last.actionEndTime, shot.actionEndTime)
                        last.points = combined
                        last.hasDrag = last.hasDrag || shot.hasDrag
                        last.center = fit.fits ? fit.center : last.center
                        compacted[compacted.count - 1] = last
                        changed = true
                        continue
                    }
                }
                compacted.append(shot)
            }
            merged = compacted
        }

        return tightenDoubleClickShots(merged, waypoints: sorted, palette: palette)
    }

    /// Start of a double-click gesture: the single click right before it at the same spot (the first
    /// press of the pair), or the double-click itself.
    private static func doubleClickGestureStart(
        at time: Double,
        focus: ZoomFocusPoint,
        clicks: [(t: Double, focus: ZoomFocusPoint)]
    ) -> Double {
        clicks
            .filter { $0.t < time - 1e-9 && $0.t >= time - doubleClickGestureWindowSeconds && $0.focus.distance(to: focus) <= 0.03 }
            .map(\.t)
            .min() ?? time
    }

    /// The camera can only change shot for a double-click when, after ~1 s of stillness on the
    /// previous shot (landed about `settleLead` before `previousActionTime`), the move still settles
    /// `settleLead` before the gesture's first click.
    private static func canSettleBefore(_ gestureStart: Double, previousActionTime: Double, move: Double) -> Bool {
        previousActionTime + minShotStillnessSeconds + move <= gestureStart + 1e-6
    }

    /// A double-click gets a tighter shot than a single click (#127): a shot holding one is framed one
    /// allowed palette step tighter, capped at the user's zoom level. When the whole shot does not fit
    /// at that level, the double-click and the actions right after it that still fit get their own shot.
    private static func tightenDoubleClickShots(
        _ shots: [ClickShot],
        waypoints: [FocusWaypoint],
        palette: ZoomPalette
    ) -> [ClickShot] {
        func makeShot(_ wps: [FocusWaypoint], zoom: Double) -> ClickShot {
            let points = wps.map(\.focus.clampedUnit)
            return ClickShot(
                actionStartTime: wps.first?.time ?? 0.0,
                actionEndTime: wps.last?.time ?? 0.0,
                points: points,
                hasDrag: wps.contains { $0.source == .drag },
                zoom: zoom,
                center: fitPoints(points, zoom: zoom, margin: shotSafeMargin).center,
                cutTime: wps.first?.time ?? 0.0
            )
        }

        let clicks = waypoints.filter { $0.source == .click }.map { (t: $0.time, focus: $0.focus.clampedUnit) }
        var result: [ClickShot] = []
        for shot in shots {
            let inShot = waypoints.filter {
                $0.time >= shot.actionStartTime - 1e-9 && $0.time <= shot.actionEndTime + 1e-9
            }
            guard shot.zoom < palette.userZoom - 1e-6,
                  let tighter = palette.allowedLevels(after: shot.zoom).filter({ $0 > shot.zoom + 1e-6 }).min(),
                  let doubleClick = inShot.first(where: \.isDoubleClick) else {
                result.append(shot)
                continue
            }
            let gestureStart = doubleClickGestureStart(at: doubleClick.time, focus: doubleClick.focus.clampedUnit, clicks: clicks)
            let wholeFit = fitPoints(shot.points, zoom: tighter, margin: shotSafeMargin)
            if wholeFit.fits {
                // Tightening changes the move into this shot: it must still settle before the shot's
                // first action (a rapid-jump wide backoff stays wide).
                if let prevShot = result.last,
                   !canSettleBefore(
                       min(shot.actionStartTime, gestureStart),
                       previousActionTime: prevShot.actionStartTime,
                       move: ZoomCameraTimeline.transitionDuration(
                           fromCenter: prevShot.center, fromZoom: prevShot.zoom, toCenter: wholeFit.center, toZoom: tighter
                       )
                   ) {
                    result.append(shot)
                    continue
                }
                var tightened = shot
                tightened.zoom = tighter
                tightened.center = wholeFit.center
                result.append(tightened)
                continue
            }
            let before = inShot.filter { $0.time < doubleClick.time }
            var run: [FocusWaypoint] = []
            for wp in inShot where wp.time >= doubleClick.time {
                guard fitPoints((run + [wp]).map(\.focus), zoom: tighter, margin: shotSafeMargin).fits else { break }
                run.append(wp)
            }
            let after = inShot.filter { $0.time >= doubleClick.time }.dropFirst(run.count)
            let runShot = makeShot(run, zoom: tighter)
            // Split only when the tighter shot can settle before the gesture's first click; otherwise the
            // camera would still be moving during the double-click.
            if let prevShot = before.isEmpty ? result.last : makeShot(before, zoom: shot.zoom),
               !canSettleBefore(
                   gestureStart,
                   previousActionTime: prevShot.actionStartTime,
                   move: ZoomCameraTimeline.transitionDuration(
                       fromCenter: prevShot.center, fromZoom: prevShot.zoom, toCenter: runShot.center, toZoom: runShot.zoom
                   )
               ) {
                result.append(shot)
                continue
            }
            if !before.isEmpty { result.append(makeShot(before, zoom: shot.zoom)) }
            result.append(runShot)
            if !after.isEmpty { result.append(makeShot(Array(after), zoom: shot.zoom)) }
        }
        return result
    }

    // MARK: - Follow Cursor Planner

    private static func planFollow(
        log: RecordingEventLog,
        videoWidth: Double,
        videoHeight: Double,
        duration: Double,
        config: ZoomPlannerConfig,
        outcomes: [ZoomActionOutcome]
    ) -> [ZoomSegment] {
        let normalizedSamples = normalizeCursorSamples(
            log.cursorSamples,
            videoWidth: videoWidth,
            videoHeight: videoHeight,
            duration: duration
        )
        let discreteTriggers = extractTriggers(
            events: log.events,
            cursorSamples: log.cursorSamples,
            videoWidth: videoWidth,
            videoHeight: videoHeight,
            duration: duration,
            config: config,
            includeDwells: false,
            outcomes: outcomes,
            scaleFactor: log.video.scaleFactor,
            carets: []
        )
        let motionIntervals = extractPurposefulMotionIntervals(samples: normalizedSamples)

        var activities: [ActivityInterval] = []
        activities.reserveCapacity(discreteTriggers.count + motionIntervals.count)

        for trigger in discreteTriggers {
            let clickTimes = trigger.source == .click ? [trigger.startTime] : []
            activities.append(
                ActivityInterval(
                    startTime: trigger.startTime,
                    endTime: trigger.endTime,
                    focus: trigger.focus,
                    source: trigger.source,
                    isDiscrete: true,
                    clickTimes: clickTimes,
                    tailHoldCap: trigger.tailHoldCap,
                    endsSession: trigger.endsSession
                )
            )
        }
        activities.append(contentsOf: motionIntervals)
        guard !activities.isEmpty else { return [] }

        activities.sort { lhs, rhs in
            if lhs.startTime != rhs.startTime {
                return lhs.startTime < rhs.startTime
            }
            let lhsRank = sourceSortRank(lhs.source)
            let rhsRank = sourceSortRank(rhs.source)
            if lhsRank != rhsRank {
                return lhsRank < rhsRank
            }
            return lhs.endTime < rhs.endTime
        }

        let allDiscreteWaypoints = discreteTriggers
            .flatMap(\.waypoints)
            .sorted { $0.time < $1.time }

        let spans = buildFollowSpans(
            activities: activities,
            discreteWaypoints: allDiscreteWaypoints,
            duration: duration,
            config: config
        )
        guard !spans.isEmpty else { return [] }

        return emitFollowSegments(
            spans: spans,
            samples: normalizedSamples,
            duration: duration,
            config: config
        )
    }

    /// Detects purposeful cursor motion bursts (`speed > 0.05 frame/s` sustained `>= 0.15 s` with
    /// displacement `>= 0.010 frame` from rest anchor, ignoring sub-`0.005` jitter and outside samples).
    private static func extractPurposefulMotionIntervals(
        samples: [NormalizedSample]
    ) -> [ActivityInterval] {
        guard samples.count >= 2 else { return [] }

        var intervals: [ActivityInterval] = []
        var runStartIndex = 0
        var lookbackIndex = 0
        var restAnchor: ZoomFocusPoint?
        var burstStartTime: Double?
        var burstStartFocus: ZoomFocusPoint?
        var burstLastTime = 0.0

        func flushBurst() {
            guard let startT = burstStartTime, let startFocus = burstStartFocus else { return }
            intervals.append(
                ActivityInterval(
                    startTime: startT,
                    endTime: max(startT, burstLastTime),
                    focus: startFocus,
                    source: .dwell,
                    isDiscrete: false,
                    clickTimes: []
                )
            )
            burstStartTime = nil
            burstStartFocus = nil
        }

        for i in 0..<samples.count {
            let sample = samples[i]
            if !sample.inside {
                flushBurst()
                restAnchor = nil
                runStartIndex = i + 1
                lookbackIndex = i + 1
                continue
            }

            if restAnchor == nil {
                restAnchor = sample.focus
                runStartIndex = i
                lookbackIndex = i
                continue
            }

            if lookbackIndex < runStartIndex {
                lookbackIndex = runStartIndex
            }
            while lookbackIndex + 1 < i,
                  (sample.t - samples[lookbackIndex + 1].t) >= followMotionMinDurationSeconds {
                lookbackIndex += 1
            }

            let ref = samples[lookbackIndex]
            let dt = sample.t - ref.t
            guard dt >= followMotionMinDurationSeconds - 1e-4 else { continue }

            let netDist = ref.focus.distance(to: sample.focus)
            let windowSpeed = netDist / dt

            if burstStartTime == nil {
                let distFromRest = restAnchor.map { sample.focus.distance(to: $0) } ?? 0.0
                if windowSpeed > followMotionSpeedThreshold,
                   netDist > followJitterFloor * 1.5,
                   distFromRest >= followMinTravelDistance {
                    // Walk back from `i` toward `lookbackIndex` to find the actual onset of motion
                    // rather than including leading stationary samples.
                    let anchor = restAnchor ?? ref.focus
                    var onsetIndex = lookbackIndex
                    for probe in lookbackIndex...i {
                        if samples[probe].focus.distance(to: anchor) > 0.002 {
                            onsetIndex = probe
                            break
                        }
                    }
                    burstStartTime = samples[onsetIndex].t
                    burstStartFocus = samples[onsetIndex].focus
                    burstLastTime = sample.t
                }
            } else {
                if windowSpeed > followMotionSpeedThreshold * 0.8 && netDist > followJitterFloor {
                    burstLastTime = sample.t
                } else {
                    flushBurst()
                    restAnchor = sample.focus
                }
            }
        }

        flushBurst()
        return intervals
    }

    private static func buildFollowSpans(
        activities: [ActivityInterval],
        discreteWaypoints: [FocusWaypoint],
        duration: Double,
        config: ZoomPlannerConfig
    ) -> [FollowSpan] {
        var spans: [FollowSpan] = []
        /// Latest motion interval that had no span to extend; a discrete action opening a span while
        /// that motion is still going on picks it up (motion that began just before the click).
        var pendingMotion: ActivityInterval?

        for activity in activities {
            // Room for the zoom-in move to land before the opening action (#127: only discrete
            // actions open spans now, so nothing earlier pulls the start ahead of the click).
            let pathStart = max(0.0, activity.startTime - config.leadInSeconds)
            let initialStart = max(0.0, pathStart - ZoomCameraTimeline.maxTransitionDuration)
            let defaultIdleHold = activity.source == .typing
                ? max(followIdleZoomOutSeconds, typingIdleZoomOutSeconds)
                : followIdleZoomOutSeconds
            let idleHold = min(defaultIdleHold, activity.tailHoldCap ?? defaultIdleHold)
            let candidateEnd = min(duration, activity.endTime + idleHold)

            if !activity.isDiscrete {
                // Purposeful motion may extend or steer an active span but never opens one (#127):
                // only a click, drag, scroll burst or typing burst can start a zoom.
                guard var last = spans.last, activity.startTime <= last.endTime else {
                    pendingMotion = activity
                    continue
                }
                last.lastActivityTime = max(last.lastActivityTime, activity.endTime)
                last.endTime = max(last.endTime, min(duration, activity.endTime + followMotionHoldSeconds))
                spans[spans.count - 1] = last
                continue
            }

            if var last = spans.last,
               (activity.startTime - last.lastActivityTime) < followBridgeGapSeconds {
                last.lastActivityTime = max(last.lastActivityTime, activity.endTime)
                // #129: a full-screen change zooms out after it settles, even if earlier actions held longer.
                last.endTime = activity.endsSession ? max(candidateEnd, last.lastActivityTime) : max(last.endTime, candidateEnd)
                if let motion = pendingMotion, motion.endTime >= activity.startTime {
                    last.lastActivityTime = max(last.lastActivityTime, motion.endTime)
                    last.endTime = max(last.endTime, min(duration, motion.endTime + followMotionHoldSeconds))
                }
                pendingMotion = nil
                last.primarySource = preferredSource(last.primarySource, activity.source)
                last.clickTimes.append(contentsOf: activity.clickTimes)
                spans[spans.count - 1] = last
            } else {
                var span = FollowSpan(
                    startTime: initialStart,
                    pathStartTime: pathStart,
                    lastActivityTime: activity.endTime,
                    endTime: candidateEnd,
                    primarySource: activity.source,
                    initialFocus: activity.focus,
                    clickTimes: activity.clickTimes,
                    discreteWaypoints: []
                )
                if let motion = pendingMotion, motion.endTime >= activity.startTime {
                    span.lastActivityTime = max(span.lastActivityTime, motion.endTime)
                    span.endTime = max(span.endTime, min(duration, motion.endTime + followMotionHoldSeconds))
                }
                pendingMotion = nil
                spans.append(span)
            }
        }

        // Bridge any consecutive spans whose unzoomed gap would cause a baked-camera pump (< 3.0 s).
        var merged: [FollowSpan] = []
        for span in spans {
            if var last = merged.last,
               (span.startTime - last.endTime) < followMinUnzoomedSegmentGapSeconds {
                last.lastActivityTime = max(last.lastActivityTime, span.lastActivityTime)
                last.endTime = max(last.endTime, span.endTime)
                last.primarySource = preferredSource(last.primarySource, span.primarySource)
                last.clickTimes.append(contentsOf: span.clickTimes)
                merged[merged.count - 1] = last
            } else {
                merged.append(span)
            }
        }

        // Attach discrete waypoints falling within each span.
        for idx in merged.indices {
            let spanStart = merged[idx].startTime
            let spanLastAct = merged[idx].lastActivityTime
            merged[idx].discreteWaypoints = discreteWaypoints.filter {
                $0.time >= spanStart - config.leadInSeconds && $0.time <= spanLastAct + 0.05
            }
        }

        return merged
    }

    private static func emitFollowSegments(
        spans: [FollowSpan],
        samples: [NormalizedSample],
        duration: Double,
        config: ZoomPlannerConfig
    ) -> [ZoomSegment] {
        let palette = ZoomPalette(config: config)
        let maxDuration = max(config.minSegmentDurationSeconds, config.maxSessionDurationSeconds)
        let outroCap = max(0.0, duration - followOutroZoomOutMarginSeconds)
        let insideSamples = samples.filter(\.inside)
        let settleLead = max(0.0, config.leadInSeconds)

        var segments: [ZoomSegment] = []

        for span in spans {
            let minStart = segments.last?.endTime ?? 0.0
            var spanStart = min(max(span.startTime, minStart), duration)
            var spanEnd = min(max(span.endTime, spanStart), duration)
            if spanEnd > outroCap {
                let minAllowedEnd = max(
                    spanStart + config.minSegmentDurationSeconds,
                    min(span.lastActivityTime + minTrimmedTailSeconds, outroCap)
                )
                spanEnd = min(spanEnd, max(minAllowedEnd, outroCap))
            }
            guard (spanEnd - spanStart) >= config.minSegmentDurationSeconds else { continue }

            let activeEnd = max(spanStart, min(span.lastActivityTime, spanEnd))

            let plannedShots: [(time: Double, focus: ZoomFocusPoint, zoom: Double)]
            if insideSamples.isEmpty {
                let clickShots = planClicksShots(
                    waypoints: span.discreteWaypoints,
                    palette: palette,
                    previousSessionZoom: nil,
                    config: config
                )
                if let firstShot = clickShots.first {
                    let entryDur = ZoomCameraTimeline.transitionDuration(
                        fromCenter: .center,
                        fromZoom: 1.0,
                        toCenter: firstShot.center,
                        toZoom: firstShot.zoom
                    )
                    let desiredStart = max(minStart, max(0.0, firstShot.actionStartTime - entryDur - settleLead))
                    spanStart = min(spanStart, desiredStart)

                    var scheduled: [(time: Double, focus: ZoomFocusPoint, zoom: Double)] = [
                        (spanStart, firstShot.center, firstShot.zoom),
                    ]
                    var prevSettle = spanStart + entryDur
                    for shot in clickShots.dropFirst() {
                        let prev = scheduled[scheduled.count - 1]
                        if abs(shot.zoom - prev.zoom) < 1e-6 && shot.center.distance(to: prev.focus) < minPurePanDistance {
                            continue
                        }
                        let moveDur = ZoomCameraTimeline.transitionDuration(
                            fromCenter: prev.focus,
                            fromZoom: prev.zoom,
                            toCenter: shot.center,
                            toZoom: shot.zoom
                        )
                        let desiredCut = shot.actionStartTime - moveDur - settleLead
                        let cutT = min(max(prevSettle + minShotStillnessSeconds, desiredCut), max(spanStart, spanEnd - 0.05))
                        guard cutT > prev.time + 1e-4,
                              cutT + moveDur + minEndHoldSeconds <= spanEnd else { continue }
                        scheduled.append((cutT, shot.center, shot.zoom))
                        prevSettle = cutT + moveDur
                    }
                    plannedShots = scheduled
                } else {
                    plannedShots = [(spanStart, span.initialFocus.clamped(forZoomLevel: palette.userZoom), palette.userZoom)]
                }
            } else {
                let path = buildFollowPath(
                    start: min(max(spanStart, span.pathStartTime), activeEnd),
                    end: activeEnd,
                    insideSamples: insideSamples,
                    discreteWaypoints: span.discreteWaypoints,
                    fallbackFocus: span.initialFocus
                )
                let shots = planFollowShots(
                    path: path,
                    spanStart: spanStart,
                    spanEnd: spanEnd,
                    minStart: minStart,
                    palette: palette,
                    settleLead: settleLead
                )
                if let first = shots.first {
                    spanStart = first.cutTime
                    plannedShots = shots.map { ($0.cutTime, $0.center, $0.zoom) }
                } else {
                    plannedShots = [(spanStart, span.initialFocus.clamped(forZoomLevel: palette.userZoom), palette.userZoom)]
                }
            }

            guard (spanEnd - spanStart) >= config.minSegmentDurationSeconds else { continue }

            // Split long spans into back-to-back segments <= maxDuration so segments stay
            // bounded and editable while panning seamlessly with 0 extra moves across seams.
            let chunkBounds = splitSpanBounds(
                start: spanStart,
                end: spanEnd,
                maxDuration: maxDuration,
                minDuration: config.minSegmentDurationSeconds
            )

            for (chunkStart, chunkEnd) in chunkBounds {
                let chunkSegment = sliceFollowChunkSegment(
                    index: segments.count,
                    start: chunkStart,
                    end: chunkEnd,
                    spanShots: plannedShots,
                    source: span.primarySource,
                    lowerZoom: palette.wideZoom,
                    upperZoom: palette.userZoom
                )
                segments.append(chunkSegment)
            }
        }

        return segments
    }

    private static func buildFollowPath(
        start: Double,
        end: Double,
        insideSamples: [NormalizedSample],
        discreteWaypoints: [FocusWaypoint],
        fallbackFocus: ZoomFocusPoint
    ) -> [FollowPathPoint] {
        // Sample inside cursor samples on a uniform 20 Hz grid and merge exact click/drag timestamps.
        var rawPoints: [FollowPathPoint] = []
        var sampleIdx = 0
        var latestFocus = insideSamples.last(where: { $0.t <= start })?.focus
            ?? insideSamples.first?.focus
            ?? fallbackFocus
        while sampleIdx < insideSamples.count && insideSamples[sampleIdx].t < start {
            latestFocus = insideSamples[sampleIdx].focus
            sampleIdx += 1
        }

        var t = start
        while t <= end + 1e-6 {
            let clampedT = min(t, end)
            while sampleIdx < insideSamples.count && insideSamples[sampleIdx].t <= clampedT {
                latestFocus = insideSamples[sampleIdx].focus
                sampleIdx += 1
            }
            rawPoints.append(
                FollowPathPoint(
                    t: clampedT,
                    focus: latestFocus.clampedUnit,
                    isClick: false,
                    isDrag: false,
                    speed: 0.0
                )
            )
            if clampedT >= end - 1e-6 { break }
            t += followGridStepSeconds
        }

        for wp in discreteWaypoints where wp.time >= start - 1e-4 && wp.time <= end + 1e-4 {
            let isClick = wp.source == .click
            let isDrag = wp.source == .drag
            if isClick || isDrag {
                rawPoints.append(
                    FollowPathPoint(
                        t: min(max(wp.time, start), end),
                        focus: wp.focus.clampedUnit,
                        isClick: isClick,
                        isDrag: isDrag,
                        speed: 0.0,
                        isDoubleClick: wp.isDoubleClick
                    )
                )
            }
        }

        rawPoints.sort { lhs, rhs in
            if abs(lhs.t - rhs.t) > 1e-6 {
                lhs.t < rhs.t
            } else {
                lhs.isClick && !rhs.isClick
            }
        }

        // Deduplicate coincident timestamps while preserving click/drag flags.
        var path: [FollowPathPoint] = []
        path.reserveCapacity(rawPoints.count)
        for pt in rawPoints {
            if var last = path.last, abs(pt.t - last.t) <= 1e-4 {
                if pt.isClick {
                    last = FollowPathPoint(
                        t: pt.t,
                        focus: pt.focus,
                        isClick: true,
                        isDrag: last.isDrag || pt.isDrag,
                        speed: 0.0,
                        isDoubleClick: pt.isDoubleClick
                    )
                } else if pt.isDrag {
                    last = FollowPathPoint(
                        t: last.t,
                        focus: last.focus,
                        isClick: last.isClick,
                        isDrag: true,
                        speed: 0.0,
                        isDoubleClick: last.isDoubleClick
                    )
                }
                path[path.count - 1] = last
            } else {
                path.append(pt)
            }
        }

        // Compute smoothed speed over a ~0.20 s window centered at each path sample.
        var leftIdx = 0
        var rightIdx = 0
        for idx in path.indices {
            let ct = path[idx].t
            while leftIdx < idx && (ct - path[leftIdx].t) > 0.10 {
                leftIdx += 1
            }
            while rightIdx + 1 < path.count && (path[rightIdx + 1].t - ct) <= 0.10 {
                rightIdx += 1
            }
            let dt = path[rightIdx].t - path[leftIdx].t
            if dt > 1e-4 {
                path[idx].speed = path[leftIdx].focus.distance(to: path[rightIdx].focus) / dt
            }
        }

        return path
    }

    private struct ReachInfo {
        let zoom: Double
        let endIndex: Int
        let duration: Double
        let center: ZoomFocusPoint
    }

    private static func computeFollowReach(
        path: [FollowPathPoint],
        from startIndex: Int,
        zoom: Double,
        margin: Double
    ) -> ReachInfo {
        var minX = path[startIndex].focus.x
        var maxX = minX
        var minY = path[startIndex].focus.y
        var maxY = minY
        var bestCenter = fitBoundingBox(
            minX: minX,
            maxX: maxX,
            minY: minY,
            maxY: maxY,
            zoom: zoom,
            margin: margin
        ).center
        var endIndex = startIndex

        if startIndex + 1 < path.count {
            for j in (startIndex + 1)..<path.count {
                let pt = path[j].focus
                let nextMinX = min(minX, pt.x)
                let nextMaxX = max(maxX, pt.x)
                let nextMinY = min(minY, pt.y)
                let nextMaxY = max(maxY, pt.y)
                let fit = fitBoundingBox(
                    minX: nextMinX,
                    maxX: nextMaxX,
                    minY: nextMinY,
                    maxY: nextMaxY,
                    zoom: zoom,
                    margin: margin
                )
                if fit.fits {
                    minX = nextMinX
                    maxX = nextMaxX
                    minY = nextMinY
                    maxY = nextMaxY
                    bestCenter = fit.center
                    endIndex = j
                } else {
                    break
                }
            }
        }

        return ReachInfo(
            zoom: zoom,
            endIndex: endIndex,
            duration: path[endIndex].t - path[startIndex].t,
            center: bestCenter
        )
    }

    /// Detects a fast point-to-point transit starting at `startIndex` (e.g. initial approach from
    /// parked corner or fast cross-screen jump between UI regions) and returns the landing index.
    private static func fastTransitLandingIndex(
        in path: [FollowPathPoint],
        from startIndex: Int,
        isOpeningShot: Bool
    ) -> Int {
        guard startIndex + 1 < path.count else { return startIndex }
        let startTime = path[startIndex].t
        let startPoint = path[startIndex].focus

        // For an opening shot, allow a tiny initial acceleration ramp (<= 0.35 s) to reach transit speed.
        var probe = startIndex
        if isOpeningShot && !path[probe].isClick && path[probe].speed < followFastTransitSpeed {
            while probe + 1 < path.count
                && (path[probe + 1].t - startTime) <= 0.35
                && !path[probe + 1].isClick
                && path[probe].speed < followFastTransitSpeed {
                probe += 1
            }
        }

        guard path[probe].speed >= followFastTransitSpeed && !path[probe].isClick else {
            return startIndex
        }

        var landing = probe
        while landing + 1 < path.count
            && (path[landing + 1].t - startTime) <= followFastTransitMaxDuration
            && !path[landing].isClick
            && path[landing].speed >= followFastTransitSpeed * 0.70 {
            landing += 1
        }

        let travelDist = startPoint.distance(to: path[landing].focus)
        guard travelDist >= followFastTransitMinDistance else { return startIndex }

        // If a click arrives within 0.25 s of slowing down, land directly on that click.
        var snap = landing
        while snap + 1 < path.count && (path[snap + 1].t - path[landing].t) <= 0.25 {
            snap += 1
            if path[snap].isClick {
                return snap
            }
        }
        return landing
    }

    private static func planFollowShots(
        path: [FollowPathPoint],
        spanStart: Double,
        spanEnd: Double,
        minStart: Double,
        palette: ZoomPalette,
        settleLead: Double
    ) -> [FollowShot] {
        guard !path.isEmpty else { return [] }

        var rawShots: [FollowShot] = []
        var idx = 0
        var prevZoom: Double?

        while idx < path.count {
            let isOpening = rawShots.isEmpty
            let landingIdx = fastTransitLandingIndex(in: path, from: idx, isOpeningShot: isOpening)

            let allowed = palette.allowedLevels(after: prevZoom)
            var reaches: [ReachInfo] = []
            reaches.reserveCapacity(allowed.count)
            for z in allowed {
                reaches.append(computeFollowReach(path: path, from: landingIdx, zoom: z, margin: shotSafeMargin))
            }

            let userReach = reaches.first(where: { abs($0.zoom - palette.userZoom) < 1e-6 })
            let midReach = palette.midZoom.flatMap { mz in
                reaches.first(where: { abs($0.zoom - mz) < 1e-6 })
            }
            let wideReach = reaches.first(where: { abs($0.zoom - palette.wideZoom) < 1e-6 })
            let prevReach = prevZoom.flatMap { pz in
                reaches.first(where: { abs($0.zoom - pz) < 1e-6 })
            }

            // Check whether a drag occurs in the upcoming ~3.0 s window (overview fits drags cleanly).
            let lookStartT = path[landingIdx].t
            var dragPoints: [ZoomFocusPoint] = []
            var window22Points: [ZoomFocusPoint] = []
            for k in landingIdx..<path.count {
                let dt = path[k].t - lookStartT
                if dt <= 2.2 {
                    window22Points.append(path[k].focus)
                }
                if dt <= 3.5 && path[k].isDrag {
                    dragPoints.append(path[k].focus)
                }
                if dt > 3.5 { break }
            }
            let hasWideDrag = dragPoints.count >= 2
                && !fitPoints(dragPoints, zoom: palette.userZoom, margin: shotSafeMargin).fits
            let window22FitsWide = fitPoints(window22Points, zoom: palette.wideZoom, margin: shotSafeMargin).fits

            var chosen: ReachInfo
            if hasWideDrag, let m = midReach, m.endIndex >= (userReach?.endIndex ?? landingIdx) {
                chosen = m
            } else if hasWideDrag, let w = wideReach {
                chosen = w
            } else if let pz = prevZoom, pz < palette.userZoom - 1e-6, let pReach = prevReach {
                // Already in an overview shot: only zoom back in to `userZoom` for a sustained calm stretch.
                if let u = userReach,
                   (u.duration >= 3.0 || (u.endIndex == path.count - 1 && u.duration >= 2.0)),
                   window22FitsWide {
                    chosen = u
                } else {
                    chosen = pReach
                }
            } else if let u = userReach {
                if u.endIndex == path.count - 1 {
                    chosen = u
                } else if let m = midReach,
                          u.duration < 2.8,
                          m.duration >= max(4.0, u.duration * 2.0) {
                    // Stepping out to 1.4x overview eliminates multiple short cuts and holds a long stretch still.
                    chosen = m
                } else if u.duration < 2.2 {
                    if let m = midReach, m.duration >= max(2.5, u.duration + 0.8) {
                        chosen = m
                    } else if let w = wideReach,
                              (w.duration >= max(2.5, u.duration + 0.8) || !window22FitsWide) {
                        chosen = w
                    } else {
                        chosen = u
                    }
                } else {
                    chosen = u
                }
            } else if let pReach = prevReach {
                chosen = pReach
            } else {
                chosen = reaches[0]
            }

            // A double-click gets one allowed palette step tighter than the chosen shot (capped at the
            // user's zoom, #127): take the tighter reach when it still covers the double-click, else end
            // this shot right before it so the next shot opens on the double-click.
            // Either change must settle before the gesture's first click, or the camera would move
            // during the double-click.
            if chosen.zoom < palette.userZoom - 1e-6,
               let doubleIdx = (landingIdx...chosen.endIndex).first(where: { path[$0].isDoubleClick }),
               let tighter = allowed.filter({ $0 > chosen.zoom + 1e-6 }).min(),
               let tighterReach = reaches.first(where: { abs($0.zoom - tighter) < 1e-6 }) {
                let gestureStart = doubleClickGestureStart(
                    at: path[doubleIdx].t,
                    focus: path[doubleIdx].focus,
                    clicks: path[max(0, landingIdx - 1)..<doubleIdx].filter(\.isClick).map { (t: $0.t, focus: $0.focus) }
                )
                let previousAction = rawShots.last.map { $0.firstClickTime ?? path[$0.landingIndex].t }
                let tighterSettles = previousAction.map { prevT in
                    canSettleBefore(gestureStart, previousActionTime: prevT, move: ZoomCameraTimeline.transitionDuration(
                        fromCenter: rawShots[rawShots.count - 1].center,
                        fromZoom: rawShots[rawShots.count - 1].zoom,
                        toCenter: tighterReach.center,
                        toZoom: tighterReach.zoom
                    ))
                } ?? true
                let thisAction = path[landingIdx..<doubleIdx].first(where: \.isClick)?.t ?? path[landingIdx].t
                let splitSettles = canSettleBefore(gestureStart, previousActionTime: thisAction, move: ZoomCameraTimeline.maxTransitionDuration)
                if tighterReach.endIndex >= doubleIdx {
                    if tighterSettles { chosen = tighterReach }
                } else if doubleIdx > landingIdx && splitSettles {
                    chosen = ReachInfo(
                        zoom: chosen.zoom,
                        endIndex: doubleIdx - 1,
                        duration: path[doubleIdx - 1].t - path[landingIdx].t,
                        center: fitPoints(path[landingIdx..<doubleIdx].map(\.focus), zoom: chosen.zoom, margin: shotSafeMargin).center
                    )
                }
            }

            var shotPoints: [ZoomFocusPoint] = []
            shotPoints.reserveCapacity(chosen.endIndex - landingIdx + 1)
            var firstClick: Double?
            var lastClick: Double?
            for k in landingIdx...chosen.endIndex {
                shotPoints.append(path[k].focus)
                if path[k].isClick {
                    if firstClick == nil { firstClick = path[k].t }
                    lastClick = path[k].t
                }
            }

            rawShots.append(
                FollowShot(
                    departureIndex: idx,
                    landingIndex: landingIdx,
                    endIndex: chosen.endIndex,
                    points: shotPoints,
                    firstClickTime: firstClick,
                    lastClickTime: lastClick,
                    zoom: chosen.zoom,
                    center: chosen.center,
                    cutTime: path[idx].t
                )
            )
            prevZoom = chosen.zoom
            idx = chosen.endIndex + 1
        }

        // Merge tiny tail shot without clicks into the previous shot if it fits within 5% margin.
        if rawShots.count >= 2 {
            let last = rawShots[rawShots.count - 1]
            let lastDur = path[last.endIndex].t - path[last.landingIndex].t
            if lastDur < minShotLengthSeconds && last.firstClickTime == nil {
                var prev = rawShots[rawShots.count - 2]
                let combined = prev.points + last.points
                let looseFit = fitPoints(combined, zoom: prev.zoom, margin: 0.05)
                if looseFit.fits {
                    prev.endIndex = last.endIndex
                    prev.points = combined
                    prev.center = looseFit.center
                    rawShots[rawShots.count - 2] = prev
                    rawShots.removeLast()
                }
            }
        }

        // Drop redundant pure-pan shots where center barely moves, and fold a same-zoom pan into the
        // previous shot when one held frame still shows the cursor (5% margin) for >= 97% of both
        // shots' path and every click in them: a brief excursion is cheaper than an extra move.
        var filtered: [FollowShot] = []
        for shot in rawShots {
            if var prev = filtered.last,
               abs(prev.zoom - shot.zoom) < 1e-6,
               prev.center.distance(to: shot.center) < minPurePanDistance
                || toleratedMergeCenter(prev, shot, path: path) != nil {
                if prev.center.distance(to: shot.center) >= minPurePanDistance,
                   let center = toleratedMergeCenter(prev, shot, path: path) {
                    prev.center = center
                }
                prev.endIndex = shot.endIndex
                prev.points.append(contentsOf: shot.points)
                if prev.firstClickTime == nil { prev.firstClickTime = shot.firstClickTime }
                if let lc = shot.lastClickTime { prev.lastClickTime = lc }
                filtered[filtered.count - 1] = prev
            } else {
                filtered.append(shot)
            }
        }
        guard !filtered.isEmpty else { return [] }
        filtered = widenRapidOpeningPair(filtered, palette: palette)

        // Predictively time each shot cut and enforce >= 1.0 s stillness between moves.
        let entryDuration = ZoomCameraTimeline.transitionDuration(
            fromCenter: .center,
            fromZoom: 1.0,
            toCenter: filtered[0].center,
            toZoom: filtered[0].zoom
        )
        var shot0Start = spanStart
        if let firstClick = filtered[0].firstClickTime {
            let neededForClick = max(minStart, max(0.0, firstClick - entryDuration - settleLead))
            // Land just before the click, no earlier: the span opens up to one move ahead of its
            // first action (#127), and zooming in sooner only frames the cursor's approach poorly.
            shot0Start = min(neededForClick, spanStart + max(0.0, ZoomCameraTimeline.maxTransitionDuration - entryDuration))
        }
        filtered[0].cutTime = shot0Start

        var scheduled: [FollowShot] = [filtered[0]]
        var prevSettle = shot0Start + entryDuration

        for k in 1..<filtered.count {
            var shot = filtered[k]
            let prev = scheduled[scheduled.count - 1]

            let moveDuration = ZoomCameraTimeline.transitionDuration(
                fromCenter: prev.center,
                fromZoom: prev.zoom,
                toCenter: shot.center,
                toZoom: shot.zoom
            )

            let depIdx = shot.departureIndex
            let tLeave = path[depIdx].t

            // Walk backward inside `prev` to find when the cursor launched toward `shot`.
            var launchIdx = depIdx
            while launchIdx > prev.landingIndex && path[launchIdx - 1].speed > 0.08 {
                launchIdx -= 1
            }
            let tDepart = path[launchIdx].t
            let departPoint = path[launchIdx].focus

            let nextContainsDepart = isPointInsideShot(
                departPoint,
                center: shot.center,
                zoom: shot.zoom,
                margin: 0.05
            )

            let desiredCut: Double
            if nextContainsDepart {
                // Case A: next shot already frames the launch position (e.g. zooming out to overview).
                // Finish reframing right as the cursor launches so it never loses the cursor.
                desiredCut = tDepart - moveDuration
            } else if shot.landingIndex > shot.departureIndex {
                // Case B1: fast transit across screen — travel with the cursor and land just before arrival/click.
                let tArrive = path[shot.landingIndex].t
                var targetFinish = tArrive - 0.12
                if let firstClick = shot.firstClickTime {
                    targetFinish = min(targetFinish, firstClick - settleLead)
                }
                desiredCut = max(tDepart - 0.12, targetFinish - moveDuration)
            } else {
                // Case B2: steady sweep approaching the safe-area edge — cut ahead before cursor exits visible frame.
                var targetCut = tLeave - moveDuration * 0.75
                if let firstClick = shot.firstClickTime {
                    targetCut = min(targetCut, firstClick - moveDuration - settleLead)
                }
                desiredCut = targetCut
            }

            var minAllowedCut = prevSettle + minShotStillnessSeconds
            if let prevLastClick = prev.lastClickTime {
                minAllowedCut = max(minAllowedCut, prevLastClick + 0.05)
            }
            let cutTime = min(max(minAllowedCut, desiredCut), max(shot0Start, spanEnd - 0.05))
            guard cutTime > prev.cutTime + 1e-4,
                  cutTime + moveDuration + minEndHoldSeconds <= spanEnd else { continue }

            shot.cutTime = cutTime
            scheduled.append(shot)
            prevSettle = cutTime + moveDuration
        }

        return refineFollowCutTimes(scheduled, path: path, spanEnd: spanEnd, settleLead: settleLead)
    }

    /// Follow (#127): Clicks only's short-gap rule for the first two shots. A second click that comes
    /// too soon after the opening click for the camera to pan with ~1 s stillness gets one shot that
    /// holds both (tightest palette level that fits), or both shots step out to the wide level.
    private static func widenRapidOpeningPair(_ shots: [FollowShot], palette: ZoomPalette) -> [FollowShot] {
        guard shots.count >= 2,
              let firstClick = shots[0].firstClickTime,
              let lastClick = shots[0].lastClickTime,
              let nextClick = shots[1].firstClickTime else { return shots }
        let first = shots[0]
        let second = shots[1]
        let move = ZoomCameraTimeline.transitionDuration(
            fromCenter: first.center, fromZoom: first.zoom, toCenter: second.center, toZoom: second.zoom
        )
        let tooShort = nextClick - firstClick < minShotStillnessSeconds + move
        guard tooShort || nextClick - lastClick <= rapidWideJumpGapSeconds else { return shots }
        // Keep the >= 0.3x hysteresis against the shot after the pair.
        func keepsHysteresis(_ zoom: Double) -> Bool {
            guard shots.count >= 3 else { return true }
            let dz = abs(shots[2].zoom - zoom)
            return dz < 1e-6 || dz >= minIntraSessionZoomDelta - 1e-6
        }
        var result = shots
        let combined = first.points + second.points
        if tooShort,
           let level = palette.allLevelsDescending.first(where: { fitPoints(combined, zoom: $0, margin: shotSafeMargin).fits }),
           level <= min(first.zoom, second.zoom) + 1e-6,
           keepsHysteresis(level) {
            var merged = first
            merged.endIndex = second.endIndex
            merged.points = combined
            merged.lastClickTime = second.lastClickTime ?? first.lastClickTime
            merged.zoom = level
            merged.center = fitPoints(combined, zoom: level, margin: shotSafeMargin).center
            result.replaceSubrange(0...1, with: [merged])
            return result
        }
        let wide = palette.wideZoom
        guard !fitPoints(combined, zoom: wide, margin: shotSafeMargin).fits,
              first.zoom > wide + 1e-6 || second.zoom > wide + 1e-6,
              keepsHysteresis(wide) else { return shots }
        for i in 0...1 {
            result[i].zoom = wide
            result[i].center = fitPoints(result[i].points, zoom: wide, margin: shotSafeMargin).center
        }
        return result
    }

    private static func toleratedMergeCenter(
        _ prev: FollowShot,
        _ next: FollowShot,
        path: [FollowPathPoint]
    ) -> ZoomFocusPoint? {
        guard abs(prev.zoom - next.zoom) < 1e-6, prev.landingIndex <= next.endIndex else { return nil }
        let points = path[prev.landingIndex...next.endIndex]
        // Candidates: the bounding-box fit plus 11 stops between the two shot centers.
        var candidates = [fitPoints(points.map(\.focus), zoom: prev.zoom, margin: 0.05).center]
        for step in 0...10 {
            let u = Double(step) / 10.0
            candidates.append(ZoomFocusPoint(
                x: prev.center.x + (next.center.x - prev.center.x) * u,
                y: prev.center.y + (next.center.y - prev.center.y) * u
            ).clamped(forZoomLevel: prev.zoom))
        }
        var best: (center: ZoomFocusPoint, inside: Int)?
        for center in candidates {
            let rect = CameraRect.clamped(centerX: center.x, centerY: center.y, zoom: prev.zoom)
            var inside = 0
            var clicksInFrame = true
            for point in points {
                let inFrame = isPoint(point.focus, insideRect: rect, margin: 0.05)
                if point.isClick && !inFrame { clicksInFrame = false; break }
                if inFrame { inside += 1 }
            }
            if clicksInFrame, inside > (best?.inside ?? -1) {
                best = (center, inside)
            }
        }
        guard let best, Double(best.inside) >= 0.97 * Double(points.count) else { return nil }
        return best.center
    }

    /// Offline cut-timing refinement. The heuristics above pick each cut from the cursor's launch and
    /// arrival; this pass then shifts every cut after the opening zoom-in by up to ±0.6 s, keeping the
    /// ≥ 1.0 s stillness between moves, and picks the time that (1) keeps every click still and in
    /// frame, then (2) leaves the cursor out of frame for the fewest path samples, then (3) moves least.
    private static func refineFollowCutTimes(
        _ shots: [FollowShot],
        path: [FollowPathPoint],
        spanEnd: Double,
        settleLead: Double
    ) -> [FollowShot] {
        guard shots.count >= 2 else { return shots }
        var result = shots
        let maxShift = 0.6
        let step = 0.025

        func moveDuration(from a: (center: ZoomFocusPoint, zoom: Double), to b: FollowShot) -> Double {
            ZoomCameraTimeline.transitionDuration(fromCenter: a.center, fromZoom: a.zoom, toCenter: b.center, toZoom: b.zoom)
        }

        var prevPose: (center: ZoomFocusPoint, zoom: Double) = (.center, 1.0)
        var prevSettle = result[0].cutTime + moveDuration(from: prevPose, to: result[0])
        prevPose = (result[0].center, result[0].zoom)

        for k in 1..<result.count {
            let shot = result[k]
            let duration = moveDuration(from: prevPose, to: shot)
            let original = shot.cutTime
            var lo = max(original - maxShift, prevSettle + minShotStillnessSeconds)
            var hi = min(original + maxShift, spanEnd - minEndHoldSeconds - duration)
            if k + 1 < result.count {
                hi = min(hi, result[k + 1].cutTime - minShotStillnessSeconds - duration)
            }
            lo = min(lo, original)
            hi = max(hi, original)

            let windowStart = lo
            let windowEnd = hi + duration
            let firstIdx = path.firstIndex { $0.t >= windowStart } ?? path.count
            let window = path[firstIdx...].prefix { $0.t <= windowEnd }

            func score(_ cut: Double) -> (clicks: Int, outside: Int, shift: Double) {
                var clickMisses = 0
                var outside = 0
                for point in window {
                    let rect = ZoomCameraTimeline.shotCutRect(
                        at: point.t,
                        cutTime: cut,
                        fromCenter: prevPose.center,
                        fromZoom: prevPose.zoom,
                        toCenter: shot.center,
                        toZoom: shot.zoom
                    )
                    let inFrame = isPoint(point.focus, insideRect: rect, margin: 0.05)
                    if !inFrame { outside += 1 }
                    if point.isClick {
                        let moving = point.t > cut - 0.05 && point.t < cut + duration + settleLead
                        if moving || !inFrame { clickMisses += 1 }
                    }
                }
                return (clickMisses, outside, abs(cut - original))
            }

            var best = (cut: original, score: score(original))
            var candidate = lo
            while candidate <= hi + 1e-9 {
                let s = score(candidate)
                if (s.clicks, s.outside, s.shift) < (best.score.clicks, best.score.outside, best.score.shift) {
                    best = (candidate, s)
                }
                candidate += step
            }

            result[k].cutTime = best.cut
            prevSettle = best.cut + duration
            prevPose = (shot.center, shot.zoom)
        }
        return result
    }

    private static func splitSpanBounds(
        start: Double,
        end: Double,
        maxDuration: Double,
        minDuration: Double
    ) -> [(Double, Double)] {
        let total = end - start
        guard total > maxDuration + 1e-6 else { return [(start, end)] }
        var bounds: [(Double, Double)] = []
        var cursor = start
        while end - cursor > maxDuration + 1e-6 {
            let remainingAfter = end - (cursor + maxDuration)
            if remainingAfter < minDuration {
                let midpoint = cursor + (end - cursor) * 0.5
                bounds.append((cursor, midpoint))
                bounds.append((midpoint, end))
                return bounds
            }
            bounds.append((cursor, cursor + maxDuration))
            cursor += maxDuration
        }
        bounds.append((cursor, end))
        return bounds
    }

    private static func sliceFollowChunkSegment(
        index: Int,
        start: Double,
        end: Double,
        spanShots: [(time: Double, focus: ZoomFocusPoint, zoom: Double)],
        source: ZoomSegment.Source,
        lowerZoom: Double,
        upperZoom: Double
    ) -> ZoomSegment {
        let activeAtStart = spanShots.last(where: { $0.time <= start + 1e-6 })
            ?? spanShots.first
            ?? (time: start, focus: .center, zoom: upperZoom)

        var chunkItems: [(time: Double, focus: ZoomFocusPoint, zoom: Double)] = [
            (time: start, focus: activeAtStart.focus, zoom: activeAtStart.zoom),
        ]
        for item in spanShots where item.time > start + 1e-4 && item.time < end - 1e-4 {
            chunkItems.append(item)
        }

        let maxZoom = chunkItems.map(\.zoom).max() ?? upperZoom
        let segmentZoom = min(max((maxZoom * 100.0).rounded() / 100.0, lowerZoom), upperZoom)

        let keyframes: [ZoomFocusKeyframe]
        if chunkItems.count <= 1 && abs(chunkItems[0].zoom - segmentZoom) < 0.01 {
            keyframes = []
        } else {
            keyframes = chunkItems.map { item in
                ZoomFocusKeyframe(
                    time: item.time,
                    focus: item.focus,
                    zoomFactor: relativeZoomFactor(for: item.zoom, segmentZoom: segmentZoom),
                    isPanEaseOut: false
                )
            }
        }

        let firstEffectiveZoom = max(1.0, segmentZoom * (keyframes.first?.zoomFactor ?? 1.0))
        let primaryFocus = chunkItems[0].focus.clamped(forZoomLevel: firstEffectiveZoom)

        let id = deterministicUUID(
            index: index,
            startTime: start,
            endTime: end,
            zoomLevel: segmentZoom,
            focus: primaryFocus,
            keyframes: keyframes
        )

        return ZoomSegment(
            id: id,
            startTime: start,
            endTime: end,
            zoomLevel: segmentZoom,
            focus: primaryFocus,
            focusKeyframes: keyframes,
            source: source
        )
    }

    private static func sourceSortRank(_ source: ZoomSegment.Source) -> Int {
        switch source {
        case .click: 0
        case .drag: 1
        case .scroll: 2
        case .dwell: 3
        case .typing: 4
        case .manual: 5
        }
    }

    private static func preferredSource(
        _ lhs: ZoomSegment.Source,
        _ rhs: ZoomSegment.Source
    ) -> ZoomSegment.Source {
        sourceSortRank(lhs) <= sourceSortRank(rhs) ? lhs : rhs
    }

    /// Generates a deterministic RFC-4122-shaped UUID using 128-bit FNV-1a mixing.
    private static func deterministicUUID(
        index: Int,
        startTime: Double,
        endTime: Double,
        zoomLevel: Double,
        focus: ZoomFocusPoint,
        keyframes: [ZoomFocusKeyframe]
    ) -> UUID {
        var payload = "\(index)|\(Int((startTime * 1000).rounded()))|\(Int((endTime * 1000).rounded()))|\(Int((zoomLevel * 1000).rounded()))|\(Int((focus.x * 10000).rounded()))|\(Int((focus.y * 10000).rounded()))"
        for kf in keyframes {
            let kfFactor = Int(((kf.zoomFactor ?? 1.0) * 1000).rounded())
            payload += ";\(Int((kf.time * 1000).rounded())),\(Int((kf.focus.x * 10000).rounded())),\(Int((kf.focus.y * 10000).rounded())),\(kfFactor),\(kf.isPanEaseOut ? 1 : 0)"
        }

        var h1: UInt64 = 0xcbf2_9ce4_8422_2325
        var h2: UInt64 = 0x8422_2325_cbf2_9ce4
        let prime: UInt64 = 0x0000_0100_0000_01b3

        for byte in payload.utf8 {
            h1 ^= UInt64(byte)
            h1 = h1 &* prime
            h2 ^= UInt64(byte ^ 0x5a)
            h2 = h2 &* prime
        }

        // Set version 4 and variant bits for valid UUID formatting.
        h1 = (h1 & 0xffff_ffff_ffff_0fff) | 0x0000_0000_0000_4000
        h2 = (h2 & 0x3fff_ffff_ffff_ffff) | 0x8000_0000_0000_0000

        let bytes: uuid_t = (
            UInt8((h1 >> 56) & 0xff), UInt8((h1 >> 48) & 0xff), UInt8((h1 >> 40) & 0xff), UInt8((h1 >> 32) & 0xff),
            UInt8((h1 >> 24) & 0xff), UInt8((h1 >> 16) & 0xff), UInt8((h1 >> 8) & 0xff), UInt8(h1 & 0xff),
            UInt8((h2 >> 56) & 0xff), UInt8((h2 >> 48) & 0xff), UInt8((h2 >> 40) & 0xff), UInt8((h2 >> 32) & 0xff),
            UInt8((h2 >> 24) & 0xff), UInt8((h2 >> 16) & 0xff), UInt8((h2 >> 8) & 0xff), UInt8(h2 & 0xff)
        )
        return UUID(uuid: bytes)
    }
}
