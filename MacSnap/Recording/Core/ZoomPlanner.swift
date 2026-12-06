import Foundation

/// Pure, deterministic Smart Zoom 2.0 planner converting an F8a `RecordingEventLog` into
/// non-overlapping, keyframed `ZoomSegment` sessions.
///
/// Pipeline stages:
/// 1. **Attention signal extraction**: combines clicks, drags (`mouseDown`→`mouseUp` with travel),
///    scroll bursts, typing bursts, and cursor dwells derived purely from `cursorSamples`
///    (requiring purposeful approach + travel from prior anchor and resting below speed threshold,
///    ignoring initial rest, idle drift, and consecutive dwells on the same spot).
/// 2. **Session grouping**: merges triggers separated by `<= sessionGapSeconds` into a single
///    continuous session ending `idleZoomOutSeconds` after the last activity.
/// 3. **Anti-pump bridging**: bridges consecutive sessions whose unzoomed gap is shorter than
///    `antiPumpMinGapSeconds`, eliminating jarring zoom-out→zoom-in cycles.
/// 4. **Adaptive framing & keyframed panning**: picks per-session zoom from the bounding box of
///    session focus points (with margin, clamped to `[minAdaptiveZoomLevel, config.zoomLevel]`),
///    emits timed `focusKeyframes` (with a subtle ease-out pan waypoint on big cross-screen jumps),
///    and derives deterministic UUIDs from segment content.
nonisolated enum ZoomPlanner {
    private struct FocusWaypoint {
        let time: Double
        let focus: ZoomFocusPoint
        let source: ZoomSegment.Source
    }

    private struct AttentionTrigger {
        let startTime: Double
        let endTime: Double
        let waypoints: [FocusWaypoint]
        let source: ZoomSegment.Source

        var focus: ZoomFocusPoint {
            waypoints.first?.focus ?? .center
        }
    }

    private struct MutableSession {
        var startTime: Double
        var lastActivityTime: Double
        var endTime: Double
        var waypoints: [FocusWaypoint]
        var primarySource: ZoomSegment.Source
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

    private static let speedLookbackSeconds = 0.08
    private static let dragWaypointIntervalSeconds = 0.25
    private static let bigJumpEaseLeadSeconds = 0.35
    private static let bigJumpMinSpanSeconds = 0.45

    static func plan(
        log: RecordingEventLog,
        config: ZoomPlannerConfig = .default
    ) -> [ZoomSegment] {
        let width = Double(log.video.width)
        let height = Double(log.video.height)
        let rawDuration = log.video.duration
        guard width.isFinite, height.isFinite, rawDuration.isFinite,
              width > 0, height > 0, rawDuration > 0,
              config.zoomLevel.isFinite, config.zoomLevel > 1.0 else {
            return []
        }

        let duration = rawDuration
        let triggers = extractTriggers(
            events: log.events,
            cursorSamples: log.cursorSamples,
            videoWidth: width,
            videoHeight: height,
            duration: duration,
            config: config
        )
        guard !triggers.isEmpty else { return [] }

        let rawSessions = buildSessions(triggers: triggers, duration: duration, config: config)
        let bridgedSessions = bridgePumpingSessions(rawSessions, config: config)
        return emitSegments(from: bridgedSessions, duration: duration, config: config)
    }

    // MARK: - Stage 1: Attention Signal Extraction

    private static func extractTriggers(
        events: [RecordingEventLog.InputEvent],
        cursorSamples: [RecordingEventLog.CursorSample],
        videoWidth: Double,
        videoHeight: Double,
        duration: Double,
        config: ZoomPlannerConfig
    ) -> [AttentionTrigger] {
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

        let normalizedSamples: [NormalizedSample] = cursorSamples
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
                NormalizedSample(
                    t: sample.t,
                    focus: ZoomFocusPoint(
                        pixelX: sample.x,
                        pixelY: sample.y,
                        videoWidth: videoWidth,
                        videoHeight: videoHeight
                    ),
                    inside: sample.inside
                )
            }

        var triggers: [AttentionTrigger] = []
        var clicksForCaret: [(t: Double, focus: ZoomFocusPoint)] = []
        var pointerAnchors: [PointerAnchor] = []
        var keyTimes: [Double] = []
        var scrollPoints: [(t: Double, focus: ZoomFocusPoint, magnitude: Double)] = []

        // 1a. Extract clicks and drags by pairing mouseDown with matching mouseUp.
        var activeDowns: [RecordingEventLog.MouseButton: (t: Double, focus: ZoomFocusPoint)] = [:]
        var mousePairs: [(downTime: Double, upTime: Double?, startFocus: ZoomFocusPoint, endFocus: ZoomFocusPoint)] = []

        for event in validEvents {
            switch event {
            case let .mouseDown(t, x, y, button, _, inside):
                guard inside else { continue }
                let focus = ZoomFocusPoint(pixelX: x, pixelY: y, videoWidth: videoWidth, videoHeight: videoHeight)
                if let previous = activeDowns[button] {
                    mousePairs.append((previous.t, nil, previous.focus, previous.focus))
                }
                activeDowns[button] = (t: t, focus: focus)
                clicksForCaret.append((t: t, focus: focus))
            case let .mouseUp(t, x, y, button, inside):
                if let down = activeDowns.removeValue(forKey: button) {
                    let endFocus = inside
                        ? ZoomFocusPoint(pixelX: x, pixelY: y, videoWidth: videoWidth, videoHeight: videoHeight)
                        : down.focus
                    mousePairs.append((down.t, max(down.t, t), down.focus, endFocus))
                }
            case let .scroll(t, x, y, deltaX, deltaY, isPrecise, inside):
                guard inside else { continue }
                let rawMag = hypot(deltaX, deltaY)
                guard rawMag.isFinite, rawMag > 0 else { continue }
                let normalizedMag = isPrecise ? rawMag : rawMag * 8.0
                let focus = ZoomFocusPoint(pixelX: x, pixelY: y, videoWidth: videoWidth, videoHeight: videoHeight)
                scrollPoints.append((t: t, focus: focus, magnitude: normalizedMag))
            case let .keyDown(t):
                keyTimes.append(t)
            }
        }
        for (_, remaining) in activeDowns.sorted(by: { $0.value.t < $1.value.t }) {
            mousePairs.append((remaining.t, nil, remaining.focus, remaining.focus))
        }
        mousePairs.sort { $0.downTime < $1.downTime }

        for pair in mousePairs {
            if let upTime = pair.upTime, upTime > pair.downTime {
                let dragWaypoints = sampleDragWaypoints(
                    startTime: pair.downTime,
                    endTime: upTime,
                    startFocus: pair.startFocus,
                    endFocus: pair.endFocus,
                    samples: normalizedSamples,
                    config: config
                )
                let maxTravel = dragWaypoints.reduce(0.0) { acc, wp in
                    max(acc, pair.startFocus.distance(to: wp.focus))
                }
                if maxTravel >= config.dragMinDistance {
                    triggers.append(
                        AttentionTrigger(
                            startTime: pair.downTime,
                            endTime: upTime,
                            waypoints: dragWaypoints,
                            source: .drag
                        )
                    )
                    pointerAnchors.append(PointerAnchor(startTime: pair.downTime, endTime: upTime, focus: pair.startFocus))
                    pointerAnchors.append(PointerAnchor(startTime: upTime, endTime: upTime, focus: pair.endFocus))
                    continue
                }
            }

            let wp = FocusWaypoint(time: pair.downTime, focus: pair.startFocus, source: .click)
            triggers.append(
                AttentionTrigger(
                    startTime: pair.downTime,
                    endTime: pair.downTime,
                    waypoints: [wp],
                    source: .click
                )
            )
            pointerAnchors.append(
                PointerAnchor(
                    startTime: pair.downTime,
                    endTime: pair.upTime ?? pair.downTime,
                    focus: pair.startFocus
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
            let focus = resolveTypingFocus(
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
                    source: .typing
                )
            )
        }

        // 1d. Derive cursor dwell triggers purely from cursorSamples.
        pointerAnchors.sort { $0.startTime < $1.startTime }
        let dwellTriggers = extractCursorDwells(
            samples: normalizedSamples,
            pointerAnchors: pointerAnchors,
            config: config
        )
        triggers.append(contentsOf: dwellTriggers)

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
                    source: .scroll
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

        var triggers: [AttentionTrigger] = []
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
                            let travelledEnough = anchor.map {
                                settledCenter.distance(to: $0) >= config.dwellMinTravelDistance
                            } ?? false
                            let approachedPurposefully = peakSpeedSinceAnchor >= config.dwellMinApproachSpeed
                            let overlapsDiscreteAction = pointerAnchors.contains { discrete in
                                discrete.endTime >= startT - 0.15
                                    && discrete.startTime <= sample.t
                                    && settledCenter.distance(to: discrete.focus) <= config.dwellDedupeDistance
                            }

                            if travelledEnough && approachedPurposefully && !overlapsDiscreteAction {
                                triggers.append(
                                    AttentionTrigger(
                                        startTime: startT,
                                        endTime: sample.t,
                                        waypoints: [FocusWaypoint(time: startT, focus: settledCenter, source: .dwell)],
                                        source: .dwell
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

        return triggers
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

    private static func buildSessions(
        triggers: [AttentionTrigger],
        duration: Double,
        config: ZoomPlannerConfig
    ) -> [MutableSession] {
        var sessions: [MutableSession] = []

        for trigger in triggers {
            let candidateStart = max(0.0, trigger.startTime - config.leadInSeconds)
            let candidateEnd = min(duration, trigger.endTime + config.idleZoomOutSeconds)

            if var last = sessions.last {
                let timeGap = trigger.startTime - last.lastActivityTime
                if timeGap <= config.sessionGapSeconds {
                    last.lastActivityTime = max(last.lastActivityTime, trigger.endTime)
                    last.endTime = max(last.endTime, candidateEnd)
                    // Keep typing bursts anchored to an existing pointer focus unless the session is pure typing.
                    if trigger.source != .typing || last.primarySource == .typing {
                        last.waypoints.append(contentsOf: trigger.waypoints)
                    }
                    last.primarySource = preferredSource(last.primarySource, trigger.source)
                    sessions[sessions.count - 1] = last
                    continue
                }
            }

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

    // MARK: - Stage 3: Anti-Pump Bridging

    private static func bridgePumpingSessions(
        _ sessions: [MutableSession],
        config: ZoomPlannerConfig
    ) -> [MutableSession] {
        guard sessions.count > 1 else { return sessions }
        let minGap = max(0.0, config.antiPumpMinGapSeconds)

        var bridged: [MutableSession] = [sessions[0]]
        bridged.reserveCapacity(sessions.count)

        for next in sessions.dropFirst() {
            var last = bridged[bridged.count - 1]
            let gap = next.startTime - last.endTime
            if gap < minGap {
                last.lastActivityTime = max(last.lastActivityTime, next.lastActivityTime)
                last.endTime = max(last.endTime, next.endTime)
                last.waypoints.append(contentsOf: next.waypoints)
                last.primarySource = preferredSource(last.primarySource, next.primarySource)
                bridged[bridged.count - 1] = last
            } else {
                bridged.append(next)
            }
        }

        return bridged
    }

    // MARK: - Stage 4: Adaptive Framing & Segment Emission

    private static func emitSegments(
        from sessions: [MutableSession],
        duration: Double,
        config: ZoomPlannerConfig
    ) -> [ZoomSegment] {
        var segments: [ZoomSegment] = []
        segments.reserveCapacity(sessions.count)

        for session in sessions {
            let minStart = segments.last?.endTime ?? 0.0
            let start = min(max(session.startTime, minStart), duration)
            let end = min(max(session.endTime, start), duration)
            guard (end - start) >= config.minSegmentDurationSeconds else {
                continue
            }

            let sessionZoom = computeAdaptiveZoom(waypoints: session.waypoints, config: config)
            let (primaryFocus, keyframes) = buildFocusKeyframes(
                waypoints: session.waypoints,
                startTime: start,
                endTime: end,
                sessionZoom: sessionZoom,
                config: config
            )

            let id = deterministicUUID(
                index: segments.count,
                startTime: start,
                endTime: end,
                zoomLevel: sessionZoom,
                focus: primaryFocus,
                keyframes: keyframes
            )

            segments.append(
                ZoomSegment(
                    id: id,
                    startTime: start,
                    endTime: end,
                    zoomLevel: sessionZoom,
                    focus: primaryFocus,
                    focusKeyframes: keyframes,
                    source: session.primarySource
                )
            )
        }

        return segments
    }

    private static func computeAdaptiveZoom(
        waypoints: [FocusWaypoint],
        config: ZoomPlannerConfig
    ) -> Double {
        let upperZoom = max(1.0, config.zoomLevel)
        let lowerZoom = min(max(1.0, config.minAdaptiveZoomLevel), upperZoom)
        guard waypoints.count > 1 else { return upperZoom }

        var minX = Double.infinity
        var maxX = -Double.infinity
        var minY = Double.infinity
        var maxY = -Double.infinity

        for wp in waypoints {
            let clamped = wp.focus.clampedUnit
            minX = min(minX, clamped.x)
            maxX = max(maxX, clamped.x)
            minY = min(minY, clamped.y)
            maxY = max(maxY, clamped.y)
        }

        let maxSpan = max(maxX - minX, maxY - minY)
        let requiredViewport = maxSpan + 2.0 * max(0.0, config.adaptiveZoomMargin)
        let rawZoom = requiredViewport > 1e-6 ? (1.0 / requiredViewport) : upperZoom
        let clamped = min(max(rawZoom, lowerZoom), upperZoom)
        let rounded = (clamped * 100.0).rounded() / 100.0
        return min(max(rounded, lowerZoom), upperZoom)
    }

    private static func buildFocusKeyframes(
        waypoints: [FocusWaypoint],
        startTime: Double,
        endTime: Double,
        sessionZoom: Double,
        config: ZoomPlannerConfig
    ) -> (primaryFocus: ZoomFocusPoint, keyframes: [ZoomFocusKeyframe]) {
        guard !waypoints.isEmpty else {
            return (ZoomFocusPoint.center.clamped(forZoomLevel: sessionZoom), [])
        }

        // Collapse consecutive waypoints on the same spot into averaged focal stops.
        struct FocalStop {
            var time: Double
            var sumX: Double
            var sumY: Double
            var count: Double

            var centroid: ZoomFocusPoint {
                ZoomFocusPoint(x: sumX / count, y: sumY / count).clampedUnit
            }
        }

        var stops: [FocalStop] = []
        for wp in waypoints {
            let pt = wp.focus.clampedUnit
            if var last = stops.last, last.centroid.distance(to: pt) < config.keyframePanThreshold {
                last.sumX += pt.x
                last.sumY += pt.y
                last.count += 1.0
                stops[stops.count - 1] = last
            } else {
                stops.append(FocalStop(time: wp.time, sumX: pt.x, sumY: pt.y, count: 1.0))
            }
        }

        if stops.count <= 1 {
            let single = (stops.first?.centroid ?? .center).clamped(forZoomLevel: sessionZoom)
            return (single, [])
        }

        let lowerZoom = min(max(1.0, config.minAdaptiveZoomLevel), sessionZoom)
        var keyframes: [ZoomFocusKeyframe] = []
        keyframes.reserveCapacity(stops.count)

        var prevRawFocus = stops[0].centroid
        var prevTime = startTime
        keyframes.append(
            ZoomFocusKeyframe(
                time: startTime,
                focus: prevRawFocus.clamped(forZoomLevel: sessionZoom),
                zoomLevel: nil
            )
        )

        for stop in stops.dropFirst() {
            let rawFocus = stop.centroid
            let arrivalTime = min(max(stop.time - config.leadInSeconds, prevTime), endTime)
            let dist = prevRawFocus.distance(to: rawFocus)

            if dist >= config.bigJumpDistance, (arrivalTime - prevTime) >= bigJumpMinSpanSeconds {
                let easedZoomRaw = max(lowerZoom, min(sessionZoom, sessionZoom * config.bigJumpZoomFactor))
                let easedZoom = (easedZoomRaw * 100.0).rounded() / 100.0
                if sessionZoom - easedZoom >= 0.05 {
                    let easeTime = min(max(prevTime + 0.15, arrivalTime - bigJumpEaseLeadSeconds), arrivalTime)
                    if easeTime > prevTime + 1e-4 && easeTime < arrivalTime - 1e-4 {
                        let midpoint = ZoomFocusPoint(
                            x: (prevRawFocus.x + rawFocus.x) * 0.5,
                            y: (prevRawFocus.y + rawFocus.y) * 0.5
                        ).clamped(forZoomLevel: easedZoom)
                        keyframes.append(
                            ZoomFocusKeyframe(
                                time: easeTime,
                                focus: midpoint,
                                zoomLevel: easedZoom
                            )
                        )
                    }
                }
            }

            keyframes.append(
                ZoomFocusKeyframe(
                    time: arrivalTime,
                    focus: rawFocus.clamped(forZoomLevel: sessionZoom),
                    zoomLevel: nil
                )
            )
            prevRawFocus = rawFocus
            prevTime = arrivalTime
        }

        return (keyframes[0].focus, keyframes)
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
            let kfZoom = Int(((kf.zoomLevel ?? zoomLevel) * 1000).rounded())
            payload += ";\(Int((kf.time * 1000).rounded())),\(Int((kf.focus.x * 10000).rounded())),\(Int((kf.focus.y * 10000).rounded())),\(kfZoom)"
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
