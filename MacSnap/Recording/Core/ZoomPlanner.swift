import Foundation

/// Pure, deterministic Smart Zoom 2.0 planner converting an F8a `RecordingEventLog` into
/// non-overlapping, keyframed `ZoomSegment` sessions.
///
/// Pipeline stages:
/// 1. **Attention signal extraction**: combines clicks, drags (`mouseDown`→`mouseUp` with travel),
///    scroll bursts, typing bursts, and cursor dwells derived purely from `cursorSamples`
///    (requiring purposeful approach + travel from prior anchor and resting below speed threshold;
///    a lone dwell cannot start a session and requires either a local scanning pattern of ≥2 dwells
///    within `dwellScanMaxGapSeconds` or an already-active session).
/// 2. **Session grouping**: merges triggers separated by `<= sessionGapSeconds`, extends explicit
///    actions by `idleZoomOutSeconds` and dwells by `dwellIdleZoomOutSeconds`, and enforces a
///    `maxSessionDurationSeconds` cap unless clicks/typing within the viewport keep it alive.
/// 3. **Sustained wide-area full-frame & anti-pump bridging**: omits sustained wide-area bouncing
///    stretches whose `±adaptiveZoomWindowSeconds` window needs `< 1.25×` (going full-frame instead
///    of clamping at `1.4×`, or holding a steady centroid when splitting would violate anti-pump),
///    then bridges consecutive same-area sessions whose unzoomed gap is shorter than `~3.0 s`
///    (`max(antiPumpMinGapSeconds, 3.0, sessionGapSeconds + 0.2)`) while keeping the shorter
///    `antiPumpMinGapSeconds` (`1.6 s` medium) tail-trim rule for cross-screen jumps.
/// 4. **Per-keyframe sliding-window adaptive zoom & panning**: trims excess idle tail near the end
///    of the recording so zoom finishes easing out before EOF, computes zoom per keyframe from a
///    `±adaptiveZoomWindowSeconds` local window (stored as relative `zoomFactor` so user zoom-slider
///    edits scale proportionally), inserts ease-out pan waypoints on big cross-screen jumps, and
///    derives deterministic UUIDs from segment content.
nonisolated enum ZoomPlanner {
    private struct FocusWaypoint {
        let time: Double
        let focus: ZoomFocusPoint
        let source: ZoomSegment.Source
        let forcedMaxZoom: Double?

        init(
            time: Double,
            focus: ZoomFocusPoint,
            source: ZoomSegment.Source,
            forcedMaxZoom: Double? = nil
        ) {
            self.time = time
            self.focus = focus
            self.source = source
            self.forcedMaxZoom = forcedMaxZoom
        }
    }

    private struct FocalStop {
        var time: Double
        var lastTime: Double
        var sumX: Double
        var sumY: Double
        var count: Double
        var primarySource: ZoomSegment.Source
        var forcedMaxZoom: Double?
        var waypoints: [FocusWaypoint]

        var centroid: ZoomFocusPoint {
            ZoomFocusPoint(x: sumX / count, y: sumY / count).clampedUnit
        }
    }

    private struct AttentionTrigger {
        let startTime: Double
        let endTime: Double
        let waypoints: [FocusWaypoint]
        let source: ZoomSegment.Source
        /// Lone cursor dwells may extend an already-active in-viewport session, but cannot start one.
        let canStartSession: Bool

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

    private static let speedLookbackSeconds = 0.08
    private static let dragWaypointIntervalSeconds = 0.25
    private static let bigJumpEaseLeadSeconds = 0.35
    private static let bigJumpMinSpanSeconds = 0.45
    private static let minTrimmedTailSeconds = 0.45
    private static let fullFrameAdaptiveZoomThreshold = 1.25
    private static let minSustainedLowZoomStops = 3
    private static let outroZoomOutMarginSeconds = 1.0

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
        guard !rawSessions.isEmpty else { return [] }

        let filteredSessions = resolveLowZoomStretches(rawSessions, duration: duration, config: config)
        guard !filteredSessions.isEmpty else { return [] }

        let bridgedSessions = bridgePumpingSessions(filteredSessions, config: config)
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
                guard inside, x >= 0, x <= videoWidth, y >= 0, y <= videoHeight else { continue }
                let focus = ZoomFocusPoint(pixelX: x, pixelY: y, videoWidth: videoWidth, videoHeight: videoHeight)
                if let previous = activeDowns[button] {
                    mousePairs.append((previous.t, nil, previous.focus, previous.focus))
                }
                activeDowns[button] = (t: t, focus: focus)
                clicksForCaret.append((t: t, focus: focus))
            case let .mouseUp(t, x, y, button, inside):
                if let down = activeDowns.removeValue(forKey: button) {
                    let upInside = inside && x >= 0 && x <= videoWidth && y >= 0 && y <= videoHeight
                    let endFocus = upInside
                        ? ZoomFocusPoint(pixelX: x, pixelY: y, videoWidth: videoWidth, videoHeight: videoHeight)
                        : down.focus
                    mousePairs.append((down.t, max(down.t, t), down.focus, endFocus))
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
                            source: .drag,
                            canStartSession: true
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
                    source: .click,
                    canStartSession: true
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
                    source: .typing,
                    canStartSession: true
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
            let tailHold = trigger.source == .dwell
                ? config.dwellIdleZoomOutSeconds
                : config.idleZoomOutSeconds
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
                    last.endTime = max(last.endTime, nextEnd)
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

    // MARK: - Stage 3: Sustained Low-Zoom Full-Frame & Anti-Pump Bridging

    private static func sameAreaAntiPumpGap(for config: ZoomPlannerConfig) -> Double {
        let minGap = max(0.0, config.antiPumpMinGapSeconds)
        guard minGap > 0 else { return 0.0 }
        return max(minGap, max(3.0, config.sessionGapSeconds + 0.2))
    }

    /// Replaces sustained wide-area bouncing stretches (whose `±adaptiveZoomWindowSeconds` local
    /// window needs `< fullFrameAdaptiveZoomThreshold` to fit) with full-frame gaps instead of
    /// clamping at `minAdaptiveZoomLevel` (`1.4×`) and panning back-and-forth across the frame.
    ///
    /// When a sustained low-zoom stretch sits in the middle of a session and splitting would create
    /// an anti-pump violation (`gap < requiredGap`), the session stays continuous at
    /// `minAdaptiveZoomLevel` (`1.4×`) and holds a steady centroid across the stretch instead of
    /// panning between the far points.
    private static func resolveLowZoomStretches(
        _ sessions: [MutableSession],
        duration: Double,
        config: ZoomPlannerConfig
    ) -> [MutableSession] {
        let upperZoom = max(1.0, config.zoomLevel)
        let lowerZoom = min(max(1.0, config.minAdaptiveZoomLevel), upperZoom)
        let lowZoomCutoff = min(fullFrameAdaptiveZoomThreshold, upperZoom)
        let windowHalf = max(0.0, config.adaptiveZoomWindowSeconds)
        let minGap = max(0.0, config.antiPumpMinGapSeconds)
        let sameAreaMinGap = sameAreaAntiPumpGap(for: config)

        var resolved: [MutableSession] = []
        resolved.reserveCapacity(sessions.count)

        for session in sessions {
            let stops = collapseFocalStops(waypoints: session.waypoints, threshold: config.keyframePanThreshold)
            guard stops.count >= minSustainedLowZoomStops else {
                resolved.append(session)
                continue
            }

            let isLowZoom: [Bool] = stops.map { stop in
                guard stop.primarySource != .drag else { return false }
                let windowWaypoints = session.waypoints.filter { abs($0.time - stop.time) <= windowHalf }
                guard windowWaypoints.count > 1 else { return false }
                return computeRawAdaptiveZoom(waypoints: windowWaypoints, config: config) < lowZoomCutoff
            }

            // Identify maximal contiguous low-zoom runs that qualify as sustained wide-area bounces.
            var sustainedRunEndByStart: [Int: Int] = [:]
            var scan = 0
            while scan < stops.count {
                if isLowZoom[scan] {
                    let runStart = scan
                    while scan + 1 < stops.count && isLowZoom[scan + 1] {
                        scan += 1
                    }
                    let runEnd = scan
                    let runCount = runEnd - runStart + 1
                    let runSpan = stops[runEnd].lastTime - stops[runStart].time
                    if runCount >= minSustainedLowZoomStops || runSpan > windowHalf {
                        sustainedRunEndByStart[runStart] = runEnd
                    }
                }
                scan += 1
            }

            guard !sustainedRunEndByStart.isEmpty else {
                resolved.append(session)
                continue
            }

            var currentStops: [FocalStop] = []
            var emittedCount = 0
            var droppedLeading = false
            var idx = 0

            func primarySource(of chunk: [FocalStop]) -> ZoomSegment.Source {
                chunk.dropFirst().reduce(chunk[0].primarySource) { preferredSource($0, $1.primarySource) }
            }

            func emitChunk(
                _ chunk: [FocalStop],
                startTime: Double,
                lastActivityTime: Double,
                endTime: Double
            ) {
                guard !chunk.isEmpty else { return }
                let clampedStart = min(max(startTime, 0.0), duration)
                let clampedEnd = min(max(endTime, clampedStart), duration)
                resolved.append(
                    MutableSession(
                        startTime: clampedStart,
                        lastActivityTime: lastActivityTime,
                        endTime: clampedEnd,
                        waypoints: chunk.flatMap(\.waypoints),
                        primarySource: primarySource(of: chunk)
                    )
                )
                emittedCount += 1
            }

            while idx < stops.count {
                if let runEnd = sustainedRunEndByStart[idx] {
                    let runStart = idx
                    if currentStops.isEmpty {
                        // Leading run (or entire session): dropping it cannot create a pump.
                        droppedLeading = true
                    } else if runEnd == stops.count - 1 {
                        // Trailing run: end the preceding zoomed chunk cleanly before the bounce begins.
                        let subStart = (emittedCount == 0 && !droppedLeading)
                            ? session.startTime
                            : max(0.0, currentStops[0].time - config.leadInSeconds)
                        let lastStop = currentStops[currentStops.count - 1]
                        let lastAct = lastStop.lastTime
                        let tailHold = lastStop.primarySource == .dwell
                            ? config.dwellIdleZoomOutSeconds
                            : config.idleZoomOutSeconds
                        let naturalEnd = min(duration, lastAct + tailHold)
                        let minSubEnd = max(
                            subStart + config.minSegmentDurationSeconds,
                            lastAct + minTrimmedTailSeconds
                        )
                        let subEnd = min(naturalEnd, max(minSubEnd, stops[runStart].time))
                        emitChunk(currentStops, startTime: subStart, lastActivityTime: lastAct, endTime: subEnd)
                        currentStops.removeAll(keepingCapacity: true)
                    } else {
                        // Middle run between `prevStop` and `nextStop`: split to full-frame only
                        // when the resulting unzoomed gap respects anti-pump.
                        let prevStop = currentStops[currentStops.count - 1]
                        let nextStop = stops[runEnd + 1]
                        let subStart = (emittedCount == 0 && !droppedLeading)
                            ? session.startTime
                            : max(0.0, currentStops[0].time - config.leadInSeconds)
                        let lastAct = prevStop.lastTime
                        let tailHold = prevStop.primarySource == .dwell
                            ? config.dwellIdleZoomOutSeconds
                            : config.idleZoomOutSeconds
                        let naturalEnd = min(duration, lastAct + tailHold)
                        let minSubEnd = max(
                            subStart + config.minSegmentDurationSeconds,
                            lastAct + minTrimmedTailSeconds
                        )
                        let rightStart = max(0.0, nextStop.time - config.leadInSeconds)
                        let sameArea = isWithinViewport(nextStop.centroid, of: prevStop.centroid, zoom: config.zoomLevel)
                        let requiredGap = sameArea ? sameAreaMinGap : minGap
                        let preferredEnd = min(naturalEnd, max(minSubEnd, stops[runStart].time))

                        if rightStart - preferredEnd >= requiredGap - 1e-6 {
                            emitChunk(currentStops, startTime: subStart, lastActivityTime: lastAct, endTime: preferredEnd)
                            currentStops.removeAll(keepingCapacity: true)
                        } else if rightStart - minSubEnd >= requiredGap - 1e-6 {
                            let trimmedEnd = min(preferredEnd, rightStart - requiredGap - 1e-4)
                            emitChunk(currentStops, startTime: subStart, lastActivityTime: lastAct, endTime: trimmedEnd)
                            currentStops.removeAll(keepingCapacity: true)
                        } else {
                            // Stretch is too short to zoom out and back in without pumping:
                            // keep zoom at `lowerZoom` and hold a steady centroid instead of
                            // panning rapidly between the far points.
                            let runSlice = stops[runStart...runEnd]
                            let sumX = runSlice.reduce(0.0) { $0 + $1.centroid.x }
                            let sumY = runSlice.reduce(0.0) { $0 + $1.centroid.y }
                            let count = Double(runSlice.count)
                            let heldCentroid = ZoomFocusPoint(x: sumX / count, y: sumY / count).clampedUnit
                            let runSource = primarySource(of: Array(runSlice))
                            let heldWaypoint = FocusWaypoint(
                                time: stops[runStart].time,
                                focus: heldCentroid,
                                source: runSource,
                                forcedMaxZoom: lowerZoom
                            )
                            currentStops.append(
                                FocalStop(
                                    time: stops[runStart].time,
                                    lastTime: stops[runEnd].lastTime,
                                    sumX: heldCentroid.x,
                                    sumY: heldCentroid.y,
                                    count: 1.0,
                                    primarySource: runSource,
                                    forcedMaxZoom: lowerZoom,
                                    waypoints: [heldWaypoint]
                                )
                            )
                        }
                    }
                    idx = runEnd + 1
                } else {
                    currentStops.append(stops[idx])
                    idx += 1
                }
            }

            if !currentStops.isEmpty {
                let subStart = (emittedCount == 0 && !droppedLeading)
                    ? session.startTime
                    : max(0.0, currentStops[0].time - config.leadInSeconds)
                let lastAct = max(session.lastActivityTime, currentStops[currentStops.count - 1].lastTime)
                emitChunk(currentStops, startTime: subStart, lastActivityTime: lastAct, endTime: session.endTime)
            }
        }

        return resolved
    }

    private static func bridgePumpingSessions(
        _ sessions: [MutableSession],
        config: ZoomPlannerConfig
    ) -> [MutableSession] {
        guard sessions.count > 1 else { return sessions }
        let minGap = max(0.0, config.antiPumpMinGapSeconds)
        let sameAreaMinGap = sameAreaAntiPumpGap(for: config)
        let maxDuration = max(config.minSegmentDurationSeconds, config.maxSessionDurationSeconds)

        var bridged: [MutableSession] = [sessions[0]]
        bridged.reserveCapacity(sessions.count)

        for next in sessions.dropFirst() {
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

            if withinViewport && withinCap {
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

    // MARK: - Stage 4: Per-Keyframe Adaptive Framing & Segment Emission

    private static func emitSegments(
        from sessions: [MutableSession],
        duration: Double,
        config: ZoomPlannerConfig
    ) -> [ZoomSegment] {
        var segments: [ZoomSegment] = []
        segments.reserveCapacity(sessions.count)

        let outroCap = duration - outroZoomOutMarginSeconds

        for session in sessions {
            let minStart = segments.last?.endTime ?? 0.0
            let start = min(max(session.startTime, minStart), duration)
            var end = min(max(session.endTime, start), duration)
            if end > outroCap {
                // Trim excess trailing idle hold near EOF so the camera finishes zooming out
                // cleanly to full frame before the recording ends.
                let minAllowedEnd = max(
                    start + config.minSegmentDurationSeconds,
                    session.lastActivityTime + minTrimmedTailSeconds
                )
                end = min(end, max(minAllowedEnd, outroCap))
            }
            guard (end - start) >= config.minSegmentDurationSeconds else {
                continue
            }

            let (sessionZoom, primaryFocus, keyframes) = buildAdaptiveKeyframes(
                waypoints: session.waypoints,
                startTime: start,
                endTime: end,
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

    private static func computeRawAdaptiveZoom(
        waypoints: [FocusWaypoint],
        config: ZoomPlannerConfig
    ) -> Double {
        let upperZoom = max(1.0, config.zoomLevel)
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
        return requiredViewport > 1e-6 ? (1.0 / requiredViewport) : upperZoom
    }

    private static func computeAdaptiveZoom(
        waypoints: [FocusWaypoint],
        config: ZoomPlannerConfig
    ) -> Double {
        let upperZoom = max(1.0, config.zoomLevel)
        let lowerZoom = min(max(1.0, config.minAdaptiveZoomLevel), upperZoom)
        let rawZoom = computeRawAdaptiveZoom(waypoints: waypoints, config: config)
        let clamped = min(max(rawZoom, lowerZoom), upperZoom)
        let rounded = (clamped * 100.0).rounded() / 100.0
        return min(max(rounded, lowerZoom), upperZoom)
    }

    private static func collapseFocalStops(
        waypoints: [FocusWaypoint],
        threshold: Double
    ) -> [FocalStop] {
        var stops: [FocalStop] = []
        for wp in waypoints {
            let pt = wp.focus.clampedUnit
            if var last = stops.last, last.centroid.distance(to: pt) < threshold {
                last.lastTime = max(last.lastTime, wp.time)
                last.sumX += pt.x
                last.sumY += pt.y
                last.count += 1.0
                last.primarySource = preferredSource(last.primarySource, wp.source)
                if let forced = wp.forcedMaxZoom {
                    last.forcedMaxZoom = last.forcedMaxZoom.map { min($0, forced) } ?? forced
                }
                last.waypoints.append(wp)
                stops[stops.count - 1] = last
            } else {
                stops.append(
                    FocalStop(
                        time: wp.time,
                        lastTime: wp.time,
                        sumX: pt.x,
                        sumY: pt.y,
                        count: 1.0,
                        primarySource: wp.source,
                        forcedMaxZoom: wp.forcedMaxZoom,
                        waypoints: [wp]
                    )
                )
            }
        }
        return stops
    }

    private static func buildAdaptiveKeyframes(
        waypoints: [FocusWaypoint],
        startTime: Double,
        endTime: Double,
        config: ZoomPlannerConfig
    ) -> (segmentZoom: Double, primaryFocus: ZoomFocusPoint, keyframes: [ZoomFocusKeyframe]) {
        let upperZoom = max(1.0, config.zoomLevel)
        let lowerZoom = min(max(1.0, config.minAdaptiveZoomLevel), upperZoom)

        guard !waypoints.isEmpty else {
            return (upperZoom, ZoomFocusPoint.center.clamped(forZoomLevel: upperZoom), [])
        }

        // Collapse consecutive waypoints on the same spot into averaged focal stops.
        let stops = collapseFocalStops(waypoints: waypoints, threshold: config.keyframePanThreshold)

        if stops.count <= 1 {
            let singleZoom = stops.first?.forcedMaxZoom.map { min(upperZoom, max(lowerZoom, $0)) } ?? upperZoom
            let single = (stops.first?.centroid ?? .center).clamped(forZoomLevel: singleZoom)
            return (singleZoom, single, [])
        }

        // Compute per-keyframe adaptive zoom over a sliding ±adaptiveZoomWindowSeconds window.
        let windowHalf = max(0.0, config.adaptiveZoomWindowSeconds)
        var localZooms: [Double] = []
        localZooms.reserveCapacity(stops.count)
        for stop in stops {
            let windowWaypoints = waypoints.filter { abs($0.time - stop.time) <= windowHalf }
            let computed = computeAdaptiveZoom(waypoints: windowWaypoints, config: config)
            let localZoom = stop.forcedMaxZoom.map { min(computed, max(lowerZoom, $0)) } ?? computed
            localZooms.append(localZoom)
        }

        let segmentZoom = max(lowerZoom, min(upperZoom, localZooms.max() ?? upperZoom))

        func relativeFactor(for targetZoom: Double) -> Double? {
            guard segmentZoom - targetZoom >= 0.02 else { return nil }
            let raw = targetZoom / segmentZoom
            return ((raw * 1000.0).rounded()) / 1000.0
        }

        var keyframes: [ZoomFocusKeyframe] = []
        keyframes.reserveCapacity(stops.count)

        var prevRawFocus = stops[0].centroid
        var prevTime = startTime
        var prevLocalZoom = localZooms[0]

        keyframes.append(
            ZoomFocusKeyframe(
                time: startTime,
                focus: prevRawFocus,
                zoomFactor: relativeFactor(for: prevLocalZoom),
                isPanEaseOut: false
            )
        )

        for idx in 1..<stops.count {
            let stop = stops[idx]
            let rawFocus = stop.centroid
            let localZoom = localZooms[idx]
            let arrivalTime = min(max(stop.time - config.leadInSeconds, prevTime), endTime)
            let dist = prevRawFocus.distance(to: rawFocus)

            if dist >= config.bigJumpDistance, (arrivalTime - prevTime) >= bigJumpMinSpanSeconds {
                let baseZoom = min(prevLocalZoom, localZoom)
                let easedZoomRaw = max(lowerZoom, min(baseZoom, baseZoom * config.bigJumpZoomFactor))
                let easedZoom = (easedZoomRaw * 100.0).rounded() / 100.0
                if baseZoom - easedZoom >= 0.05 {
                    let easeTime = min(max(prevTime + 0.15, arrivalTime - bigJumpEaseLeadSeconds), arrivalTime)
                    if easeTime > prevTime + 1e-4 && easeTime < arrivalTime - 1e-4 {
                        let midpoint = ZoomFocusPoint(
                            x: (prevRawFocus.x + rawFocus.x) * 0.5,
                            y: (prevRawFocus.y + rawFocus.y) * 0.5
                        ).clampedUnit
                        keyframes.append(
                            ZoomFocusKeyframe(
                                time: easeTime,
                                focus: midpoint,
                                zoomFactor: relativeFactor(for: easedZoom),
                                isPanEaseOut: true
                            )
                        )
                    }
                }
            }

            keyframes.append(
                ZoomFocusKeyframe(
                    time: arrivalTime,
                    focus: rawFocus,
                    zoomFactor: relativeFactor(for: localZoom),
                    isPanEaseOut: false
                )
            )
            prevRawFocus = rawFocus
            prevTime = arrivalTime
            prevLocalZoom = localZoom
        }

        let firstEffectiveZoom = max(1.0, segmentZoom * (keyframes[0].zoomFactor ?? 1.0))
        let primaryFocus = keyframes[0].focus.clamped(forZoomLevel: firstEffectiveZoom)
        return (segmentZoom, primaryFocus, keyframes)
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
