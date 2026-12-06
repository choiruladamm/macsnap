import Foundation

/// Pure, deterministic auto-zoom planner converting an F8a `RecordingEventLog` into
/// non-overlapping, keyframed `ZoomSegment` sessions.
///
/// Supports two planning styles (`config.style`):
/// - **Follow cursor (`.follow`, default)**: treats clicks, drags, scrolls, typing bursts, and
///   purposeful cursor motion (`> 0.05 frame/s` sustained `≥ 0.15 s`, ignoring sub-0.005 jitter)
///   as activity; zooms in quickly, bridges gaps `< 3.0 s`, fits the `±2 s` cursor window clamped
///   to `[1.25×, user zoom level]`, slew-rate limits intra-session zoom changes (`≤ 0.25×/s`),
///   and emits sparse dead-zone-aligned keyframes so `ZoomCameraTimeline` follows calmly.
/// - **Clicks only (`.clicks`)**: uses explicit triggers (click, drag, scroll, typing burst, and
///   deliberate hover dwell clusters); cursor motion alone never zooms. Wide stretches that need
///   `< 1.25×` stay zoomed at a `1.25×` panning overview instead of dropping clicks.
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

    private struct ActivityInterval {
        let startTime: Double
        let endTime: Double
        let focus: ZoomFocusPoint
        let source: ZoomSegment.Source
        let isDiscrete: Bool
        let clickTimes: [Double]
    }

    private struct FollowSpan {
        var startTime: Double
        var lastActivityTime: Double
        var endTime: Double
        var primarySource: ZoomSegment.Source
        var initialFocus: ZoomFocusPoint
        var startsWithDiscrete: Bool
        var clickTimes: [Double]
        var discreteWaypoints: [FocusWaypoint]
    }

    private static let speedLookbackSeconds = 0.08
    private static let dragWaypointIntervalSeconds = 0.25
    private static let minTrimmedTailSeconds = 0.45
    private static let overviewZoomLevel = 1.25
    private static let outroZoomOutMarginSeconds = 1.0
    private static let maxIntraSessionZoomRate = 0.25
    private static let bigJumpPanLeadSeconds = 0.42

    // Follow-cursor constants
    private static let followMotionSpeedThreshold = 0.05
    private static let followMotionMinDurationSeconds = 0.15
    private static let followJitterFloor = 0.005
    private static let followMinTravelDistance = 0.010
    private static let followBridgeGapSeconds = 3.0
    private static let followIdleZoomOutSeconds = 2.0
    private static let followMinUnzoomedSegmentGapSeconds = 3.4
    private static let followOutroZoomOutMarginSeconds = 0.65
    private static let followAdaptiveZoomMargin = 0.165
    private static let followGridStepSeconds = 0.05
    private static let followMinZoomKeyframeDelta = 0.05
    private static let followMinZoomKeyframeInterval = 0.35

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

        switch config.style {
        case .follow:
            return planFollow(
                log: log,
                videoWidth: width,
                videoHeight: height,
                duration: rawDuration,
                config: config
            )
        case .clicks:
            return planClicks(
                log: log,
                videoWidth: width,
                videoHeight: height,
                duration: rawDuration,
                config: config
            )
        }
    }

    private static func planClicks(
        log: RecordingEventLog,
        videoWidth: Double,
        videoHeight: Double,
        duration: Double,
        config: ZoomPlannerConfig
    ) -> [ZoomSegment] {
        let normalizedSamples = normalizeCursorSamples(
            log.cursorSamples,
            videoWidth: videoWidth,
            videoHeight: videoHeight,
            duration: duration
        )
        let triggers = extractTriggers(
            events: log.events,
            cursorSamples: log.cursorSamples,
            videoWidth: videoWidth,
            videoHeight: videoHeight,
            duration: duration,
            config: config,
            includeDwells: true
        )
        guard !triggers.isEmpty else { return [] }

        let rawSessions = buildSessions(triggers: triggers, duration: duration, config: config)
        guard !rawSessions.isEmpty else { return [] }

        let bridgedSessions = bridgePumpingSessions(rawSessions, config: config)
        let hasInsideCursorSamples = normalizedSamples.contains(where: \.inside)
        return emitSegments(
            from: bridgedSessions,
            hasCursorSamples: hasInsideCursorSamples,
            duration: duration,
            config: config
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
        includeDwells: Bool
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

    // MARK: - Stage 3: Anti-Pump Bridging (Clicks Only)

    private static func sameAreaAntiPumpGap(for config: ZoomPlannerConfig) -> Double {
        let minGap = max(0.0, config.antiPumpMinGapSeconds)
        guard minGap > 0 else { return 0.0 }
        return max(minGap, max(3.0, config.sessionGapSeconds + 0.2))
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

    // MARK: - Stage 4: Per-Keyframe Adaptive Framing & Segment Emission (Clicks Only)

    /// Minimum lead-in (seconds) needed for `ZoomCameraTimeline`'s zoom spring to cross `1.20×`
    /// (targeting `1.21×` for margin) when entering from `1.0×`.
    private static func requiredZoomInLeadIn(
        forTargetZoom targetZoom: Double,
        baseLeadIn: Double
    ) -> Double {
        let safeBase = max(0.0, baseLeadIn)
        guard targetZoom > 1.21 else { return max(safeBase, 0.45) }
        let targetScale = 1.0 / targetZoom
        let thresholdScale = 1.0 / 1.21
        let progress = min(max((1.0 - thresholdScale) / (1.0 - targetScale), 0.0), 0.99)
        var u = 1.5
        for _ in 0..<8 {
            let expNegU = exp(-u)
            let f = 1.0 - (1.0 + u) * expNegU - progress
            let df = u * expNegU
            guard df > 1e-9 else { break }
            u = max(0.05, u - f / df)
        }
        let springOmega = ZoomCameraTimeline.Config.default.zoomOmega
        return max(safeBase, u / springOmega)
    }

    /// Applies a bidirectional min-envelope slew limiter so `|zooms[j] - zooms[i]| <= maxRate * |times[j] - times[i]|`
    /// while never exceeding the raw adaptive zoom needed to frame local activity.
    private static func slewLimitZooms(
        times: [Double],
        rawZooms: [Double],
        maxRate: Double,
        lowerZoom: Double,
        upperZoom: Double
    ) -> [Double] {
        guard times.count == rawZooms.count, times.count > 1, maxRate > 0 else { return rawZooms }
        var result = rawZooms
        for idx in stride(from: result.count - 2, through: 0, by: -1) {
            let dt = max(0.0, times[idx + 1] - times[idx])
            result[idx] = min(result[idx], result[idx + 1] + maxRate * dt)
        }
        for idx in 1..<result.count {
            let dt = max(0.0, times[idx] - times[idx - 1])
            result[idx] = min(result[idx], result[idx - 1] + maxRate * dt)
        }
        return result.map { z in
            let clamped = min(max(z, lowerZoom), upperZoom)
            let rounded = (clamped * 100.0).rounded() / 100.0
            return min(max(rounded, lowerZoom), upperZoom)
        }
    }

    private static func emitSegments(
        from sessions: [MutableSession],
        hasCursorSamples: Bool,
        duration: Double,
        config: ZoomPlannerConfig
    ) -> [ZoomSegment] {
        var segments: [ZoomSegment] = []
        segments.reserveCapacity(sessions.count)

        let outroCap = duration - outroZoomOutMarginSeconds

        for session in sessions {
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

            // Compute initial adaptive framing first so low-zoom overview starts can pull
            // `start` slightly earlier for the spring to reach >= 1.2x by the first click.
            let preview = buildAdaptiveKeyframes(
                waypoints: session.waypoints,
                startTime: baseStart,
                endTime: end,
                hasCursorSamples: hasCursorSamples,
                config: config
            )
            let initialEffectiveZoom = max(
                1.0,
                preview.segmentZoom * (preview.keyframes.first?.zoomFactor ?? 1.0)
            )
            let firstTriggerTime = session.waypoints.first?.time ?? baseStart
            let neededLeadIn = requiredZoomInLeadIn(
                forTargetZoom: initialEffectiveZoom,
                baseLeadIn: config.leadInSeconds
            )
            let adjustedStart = min(baseStart, max(minStart, max(0.0, firstTriggerTime - neededLeadIn)))

            // If dynamic overview lead-in pulled `adjustedStart` earlier, preserve the
            // anti-pump gap against the previously emitted segment.
            if adjustedStart < baseStart - 1e-6, let prevIndex = segments.indices.last {
                var prev = segments[prevIndex]
                let prevFocus = prev.focus(at: prev.endTime)
                let nextFocus = session.firstFocus
                let sameArea = isWithinViewport(nextFocus, of: prevFocus, zoom: config.zoomLevel)
                let requiredGap = sameArea ? sameAreaAntiPumpGap(for: config) : max(0.0, config.antiPumpMinGapSeconds)
                let currentGap = adjustedStart - prev.endTime
                if currentGap > 0.02 && currentGap < requiredGap - 1e-6 {
                    let desiredPrevEnd = adjustedStart - requiredGap - 1e-4
                    let prevLastActivity = prev.focusKeyframes.last?.time ?? prev.startTime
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

            let (sessionZoom, primaryFocus, keyframes): (Double, ZoomFocusPoint, [ZoomFocusKeyframe])
            if abs(adjustedStart - baseStart) > 1e-6 {
                (sessionZoom, primaryFocus, keyframes) = buildAdaptiveKeyframes(
                    waypoints: session.waypoints,
                    startTime: adjustedStart,
                    endTime: end,
                    hasCursorSamples: hasCursorSamples,
                    config: config
                )
            } else {
                (sessionZoom, primaryFocus, keyframes) = preview
            }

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
        hasCursorSamples: Bool,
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

        // Compute per-keyframe adaptive zoom over a sliding ±adaptiveZoomWindowSeconds window,
        // then slew-rate limit so zoom changes stay <= 0.25x/s inside the session.
        let windowHalf = max(0.0, config.adaptiveZoomWindowSeconds)
        var rawLocalZooms: [Double] = []
        rawLocalZooms.reserveCapacity(stops.count)
        for stop in stops {
            let windowWaypoints = waypoints.filter { abs($0.time - stop.time) <= windowHalf }
            let computed = computeAdaptiveZoom(waypoints: windowWaypoints, config: config)
            let localZoom = stop.forcedMaxZoom.map { min(computed, max(lowerZoom, $0)) } ?? computed
            rawLocalZooms.append(localZoom)
        }
        let localZooms = slewLimitZooms(
            times: stops.map(\.time),
            rawZooms: rawLocalZooms,
            maxRate: maxIntraSessionZoomRate,
            lowerZoom: lowerZoom,
            upperZoom: upperZoom
        )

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

        let overviewCutoff = lowerZoom + 0.02
        var skippedOverviewTime: Double?
        for idx in 1..<stops.count {
            let stop = stops[idx]
            let rawFocus = stop.centroid
            let localZoom = localZooms[idx]

            // Inside a steady 1.25x overview stretch with live cursor samples (excluding explicit drags),
            // let ZoomCameraTimeline's dead-zone follow pan smoothly toward each click without
            // re-anchoring every click and fighting the dead-zone.
            if hasCursorSamples,
               stop.primarySource != .drag,
               prevLocalZoom <= overviewCutoff,
               localZoom <= overviewCutoff {
                prevRawFocus = rawFocus
                skippedOverviewTime = stop.time
                continue
            }

            // Skip tiny intra-deadzone intermediate drag micro-stops when live cursor samples
            // already drive dead-zone follow, while preserving full drag travel to the endpoint.
            if hasCursorSamples,
               idx < stops.count - 1,
               stop.primarySource == .drag,
               prevRawFocus.distance(to: rawFocus) < 0.08,
               abs(localZoom - prevLocalZoom) < 0.12 {
                continue
            }

            // When leaving a skipped overview stretch, anchor the end of the overview at the
            // last overview stop so any subsequent zoom-in ramp begins AFTER the overview ends.
            if let holdTime = skippedOverviewTime {
                let clampedHold = min(max(holdTime, prevTime), endTime)
                if clampedHold > prevTime + 1e-4 {
                    keyframes.append(
                        ZoomFocusKeyframe(
                            time: clampedHold,
                            focus: prevRawFocus,
                            zoomFactor: relativeFactor(for: prevLocalZoom),
                            isPanEaseOut: false
                        )
                    )
                    prevTime = clampedHold
                }
                skippedOverviewTime = nil
            }

            let dist = prevRawFocus.distance(to: rawFocus)
            let panLead = dist >= config.bigJumpDistance
                ? max(config.leadInSeconds, bigJumpPanLeadSeconds)
                : config.leadInSeconds
            let arrivalTime = min(max(stop.time - panLead, prevTime), endTime)

            // Ramp large zoom-level changes across intermediate steps so ZoomCameraTimeline
            // never steps > 0.3x within 1 s.
            let zoomDelta = abs(localZoom - prevLocalZoom)
            let span = arrivalTime - prevTime
            if zoomDelta > 0.14 && span > 0.55 {
                let steps = max(2, Int(ceil(zoomDelta / 0.12)))
                for step in 1..<steps {
                    let frac = Double(step) / Double(steps)
                    let stepTime = prevTime + span * frac
                    let stepZoom = prevLocalZoom + (localZoom - prevLocalZoom) * frac
                    let stepFocus = ZoomFocusPoint(
                        x: prevRawFocus.x + (rawFocus.x - prevRawFocus.x) * frac,
                        y: prevRawFocus.y + (rawFocus.y - prevRawFocus.y) * frac
                    ).clampedUnit
                    keyframes.append(
                        ZoomFocusKeyframe(
                            time: stepTime,
                            focus: stepFocus,
                            zoomFactor: relativeFactor(for: stepZoom),
                            isPanEaseOut: false
                        )
                    )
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

    // MARK: - Follow Cursor Planner

    private static func planFollow(
        log: RecordingEventLog,
        videoWidth: Double,
        videoHeight: Double,
        duration: Double,
        config: ZoomPlannerConfig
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
            includeDwells: false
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
                    clickTimes: clickTimes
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

        for activity in activities {
            let initialStart = activity.isDiscrete
                ? max(0.0, activity.startTime - config.leadInSeconds)
                : activity.startTime
            let candidateEnd = min(duration, activity.endTime + followIdleZoomOutSeconds)

            if var last = spans.last,
               (activity.startTime - last.lastActivityTime) < followBridgeGapSeconds {
                last.lastActivityTime = max(last.lastActivityTime, activity.endTime)
                last.endTime = max(last.endTime, candidateEnd)
                last.primarySource = preferredSource(last.primarySource, activity.source)
                last.clickTimes.append(contentsOf: activity.clickTimes)
                spans[spans.count - 1] = last
            } else {
                spans.append(
                    FollowSpan(
                        startTime: initialStart,
                        lastActivityTime: activity.endTime,
                        endTime: candidateEnd,
                        primarySource: activity.source,
                        initialFocus: activity.focus,
                        startsWithDiscrete: activity.isDiscrete,
                        clickTimes: activity.clickTimes,
                        discreteWaypoints: []
                    )
                )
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
        let upperZoom = max(1.0, config.zoomLevel)
        let lowerZoom = min(max(1.0, min(overviewZoomLevel, config.minAdaptiveZoomLevel)), upperZoom)
        let windowHalf = max(0.0, config.adaptiveZoomWindowSeconds)
        let maxDuration = max(config.minSegmentDurationSeconds, config.maxSessionDurationSeconds)
        let outroCap = max(0.0, duration - followOutroZoomOutMarginSeconds)
        let insideSamples = samples.filter(\.inside)
        let deadZoneFraction = ZoomCameraTimeline.Config.default.deadZoneHalfFraction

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

            // Compute raw ±2 s adaptive zoom along a fine grid across the span, then slew-limit.
            let sampleSpanEnd = max(spanStart, min(span.lastActivityTime, spanEnd))
            let gridTimes = buildFollowTimeGrid(start: spanStart, end: spanEnd, step: followGridStepSeconds)
            let rawGridZooms = computeFollowGridZooms(
                gridTimes: gridTimes,
                insideSamples: insideSamples,
                discreteWaypoints: span.discreteWaypoints,
                windowHalf: windowHalf,
                activeWindowStart: spanStart,
                activeWindowEnd: sampleSpanEnd,
                lowerZoom: lowerZoom,
                upperZoom: upperZoom
            )
            let smoothGridZooms = slewLimitZooms(
                times: gridTimes,
                rawZooms: rawGridZooms,
                maxRate: maxIntraSessionZoomRate,
                lowerZoom: lowerZoom,
                upperZoom: upperZoom
            )

            // Guarantee R1 for any click right at the start of the span: ensure enough lead-in
            // for the zoom spring to cross 1.2x by click time.
            let initialZoom = smoothGridZooms.first ?? upperZoom
            if let firstClickTime = span.clickTimes.min() {
                let neededLeadIn = requiredZoomInLeadIn(
                    forTargetZoom: initialZoom,
                    baseLeadIn: config.leadInSeconds
                )
                let desiredStart = max(minStart, max(0.0, firstClickTime - neededLeadIn))
                if desiredStart < spanStart {
                    spanStart = desiredStart
                }
            }

            // Recompute grid if spanStart moved earlier for R1 lead-in.
            let finalTimes: [Double]
            let finalZooms: [Double]
            if abs(spanStart - (gridTimes.first ?? spanStart)) > 1e-6 {
                finalTimes = buildFollowTimeGrid(start: spanStart, end: spanEnd, step: followGridStepSeconds)
                let rawAdjusted = computeFollowGridZooms(
                    gridTimes: finalTimes,
                    insideSamples: insideSamples,
                    discreteWaypoints: span.discreteWaypoints,
                    windowHalf: windowHalf,
                    activeWindowStart: spanStart,
                    activeWindowEnd: sampleSpanEnd,
                    lowerZoom: lowerZoom,
                    upperZoom: upperZoom
                )
                finalZooms = slewLimitZooms(
                    times: finalTimes,
                    rawZooms: rawAdjusted,
                    maxRate: maxIntraSessionZoomRate,
                    lowerZoom: lowerZoom,
                    upperZoom: upperZoom
                )
            } else {
                finalTimes = gridTimes
                finalZooms = smoothGridZooms
            }

            // Simulate the dead-zone anchor along the span so zoom-change keyframes align with
            // `ZoomCameraTimeline`'s live anchor and never yank the camera.
            let simulatedAnchors = simulateFollowAnchors(
                gridTimes: finalTimes,
                gridZooms: finalZooms,
                insideSamples: insideSamples,
                discreteWaypoints: span.discreteWaypoints,
                initialFocus: span.initialFocus,
                deadZoneFraction: deadZoneFraction
            )
            let gridCursors = sampleGridCursors(
                gridTimes: finalTimes,
                insideSamples: insideSamples,
                fallbackFocus: span.initialFocus
            )

            // Plan sparse keyframes across the full span FIRST so 15 s chunk boundaries
            // never interrupt an in-flight pan lead or reset the camera anchor.
            let spanKeyframes = buildFollowSpanKeyframes(
                start: spanStart,
                end: spanEnd,
                gridTimes: finalTimes,
                gridZooms: finalZooms,
                gridAnchors: simulatedAnchors,
                gridCursors: gridCursors,
                hasCursorSamples: !insideSamples.isEmpty,
                discreteWaypoints: span.discreteWaypoints,
                lowerZoom: lowerZoom,
                upperZoom: upperZoom,
                config: config
            )

            // Split long spans into back-to-back segments <= maxDuration so segments stay
            // bounded and editable while panning seamlessly with 0 zoom dips.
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
                    spanKeyframes: spanKeyframes,
                    source: span.primarySource,
                    lowerZoom: lowerZoom,
                    upperZoom: upperZoom
                )
                segments.append(chunkSegment)
            }
        }

        return segments
    }

    private static func buildFollowTimeGrid(start: Double, end: Double, step: Double) -> [Double] {
        guard end > start else { return [start] }
        let safeStep = max(0.05, step)
        var times: [Double] = [start]
        var t = start + safeStep
        while t < end - 1e-4 {
            times.append(t)
            t += safeStep
        }
        times.append(end)
        return times
    }

    private static func computeFollowGridZooms(
        gridTimes: [Double],
        insideSamples: [NormalizedSample],
        discreteWaypoints: [FocusWaypoint],
        windowHalf: Double,
        activeWindowStart: Double,
        activeWindowEnd: Double,
        lowerZoom: Double,
        upperZoom: Double
    ) -> [Double] {
        var result: [Double] = []
        result.reserveCapacity(gridTimes.count)

        var leftSampleIdx = 0
        var rightSampleIdx = 0

        for t in gridTimes {
            // During trailing idle after `activeWindowEnd`, hold the zoom level steady rather
            // than shrinking the lookback window and artificially zooming in before exit.
            let evalT = min(t, activeWindowEnd)
            let winStart = max(activeWindowStart, evalT - windowHalf)
            let winEnd = min(activeWindowEnd, evalT + windowHalf)

            var minX = Double.infinity
            var maxX = -Double.infinity
            var minY = Double.infinity
            var maxY = -Double.infinity
            var pointCount = 0

            if !insideSamples.isEmpty {
                while leftSampleIdx < insideSamples.count && insideSamples[leftSampleIdx].t < winStart {
                    leftSampleIdx += 1
                }
                if rightSampleIdx < leftSampleIdx {
                    rightSampleIdx = leftSampleIdx
                }
                while rightSampleIdx < insideSamples.count && insideSamples[rightSampleIdx].t <= winEnd {
                    rightSampleIdx += 1
                }
                for idx in leftSampleIdx..<rightSampleIdx {
                    let pt = insideSamples[idx].focus.clampedUnit
                    minX = min(minX, pt.x)
                    maxX = max(maxX, pt.x)
                    minY = min(minY, pt.y)
                    maxY = max(maxY, pt.y)
                    pointCount += 1
                }
            }

            if pointCount < 2 {
                for wp in discreteWaypoints where wp.time >= winStart && wp.time <= winEnd {
                    let pt = wp.focus.clampedUnit
                    minX = min(minX, pt.x)
                    maxX = max(maxX, pt.x)
                    minY = min(minY, pt.y)
                    maxY = max(maxY, pt.y)
                    pointCount += 1
                }
            }

            if pointCount < 2 {
                result.append(upperZoom)
            } else {
                let maxSpan = max(maxX - minX, maxY - minY)
                let requiredViewport = maxSpan + 2.0 * followAdaptiveZoomMargin
                let raw = requiredViewport > 1e-6 ? (1.0 / requiredViewport) : upperZoom
                result.append(min(max(raw, lowerZoom), upperZoom))
            }
        }

        return result
    }

    private static func simulateFollowAnchors(
        gridTimes: [Double],
        gridZooms: [Double],
        insideSamples: [NormalizedSample],
        discreteWaypoints: [FocusWaypoint],
        initialFocus: ZoomFocusPoint,
        deadZoneFraction: Double
    ) -> [ZoomFocusPoint] {
        guard let firstTime = gridTimes.first, let firstZoom = gridZooms.first else { return [] }

        // Resolve initial anchor at spanStart from the nearest inside sample or initialFocus.
        let startRawFocus: ZoomFocusPoint
        if let sampleAtStart = insideSamples.last(where: { $0.t <= firstTime }) ?? insideSamples.first(where: { $0.t >= firstTime }) {
            startRawFocus = sampleAtStart.focus
        } else {
            startRawFocus = initialFocus
        }
        var anchor = startRawFocus.clamped(forZoomLevel: firstZoom)
        var anchors: [ZoomFocusPoint] = []
        anchors.reserveCapacity(gridTimes.count)

        var sampleIdx = insideSamples.firstIndex(where: { $0.t >= firstTime }) ?? insideSamples.count
        var wpIdx = 0

        for idx in gridTimes.indices {
            let t = gridTimes[idx]
            let z = max(1.0, gridZooms[idx])
            let scale = 1.0 / z
            let halfSpan = scale * 0.5
            let deadZone = scale * min(max(deadZoneFraction, 0.0), 0.45)

            if !insideSamples.isEmpty {
                while sampleIdx < insideSamples.count && insideSamples[sampleIdx].t <= t {
                    let pt = insideSamples[sampleIdx].focus
                    let dx = pt.x - anchor.x
                    let dy = pt.y - anchor.y
                    if abs(dx) > deadZone {
                        anchor.x = pt.x - (dx > 0 ? deadZone : -deadZone)
                    }
                    if abs(dy) > deadZone {
                        anchor.y = pt.y - (dy > 0 ? deadZone : -deadZone)
                    }
                    anchor.x = min(max(anchor.x, halfSpan), 1.0 - halfSpan)
                    anchor.y = min(max(anchor.y, halfSpan), 1.0 - halfSpan)
                    sampleIdx += 1
                }
            } else {
                while wpIdx < discreteWaypoints.count && discreteWaypoints[wpIdx].time <= t + 0.05 {
                    anchor = discreteWaypoints[wpIdx].focus.clamped(forZoomLevel: z)
                    wpIdx += 1
                }
            }

            anchor.x = min(max(anchor.x, halfSpan), 1.0 - halfSpan)
            anchor.y = min(max(anchor.y, halfSpan), 1.0 - halfSpan)
            anchors.append(anchor)
        }

        return anchors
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

    private static func sampleGrid(
        at time: Double,
        gridTimes: [Double],
        gridZooms: [Double],
        gridAnchors: [ZoomFocusPoint]
    ) -> (zoom: Double, anchor: ZoomFocusPoint) {
        guard !gridTimes.isEmpty else { return (1.0, .center) }
        if time <= gridTimes[0] { return (gridZooms[0], gridAnchors[0]) }
        let lastIdx = gridTimes.count - 1
        if time >= gridTimes[lastIdx] { return (gridZooms[lastIdx], gridAnchors[lastIdx]) }

        var lo = 0
        var hi = lastIdx
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if gridTimes[mid] <= time {
                lo = mid
            } else {
                hi = mid
            }
        }
        let span = gridTimes[hi] - gridTimes[lo]
        let u = span > 1e-9 ? min(max((time - gridTimes[lo]) / span, 0.0), 1.0) : 0.0
        let zoom = gridZooms[lo] + (gridZooms[hi] - gridZooms[lo]) * u
        let anchor = ZoomFocusPoint(
            x: gridAnchors[lo].x + (gridAnchors[hi].x - gridAnchors[lo].x) * u,
            y: gridAnchors[lo].y + (gridAnchors[hi].y - gridAnchors[lo].y) * u
        ).clampedUnit
        return (zoom, anchor)
    }

    private static func sampleGridCursors(
        gridTimes: [Double],
        insideSamples: [NormalizedSample],
        fallbackFocus: ZoomFocusPoint
    ) -> [ZoomFocusPoint] {
        guard !insideSamples.isEmpty else {
            return Array(repeating: fallbackFocus, count: gridTimes.count)
        }
        var cursors: [ZoomFocusPoint] = []
        cursors.reserveCapacity(gridTimes.count)
        var sampleIdx = 0
        var latest = insideSamples[0].focus
        for t in gridTimes {
            while sampleIdx < insideSamples.count && insideSamples[sampleIdx].t <= t {
                latest = insideSamples[sampleIdx].focus
                sampleIdx += 1
            }
            cursors.append(latest)
        }
        return cursors
    }

    private struct PlannedFollowKeyframe {
        let time: Double
        let focus: ZoomFocusPoint
        let zoom: Double
        let isPanLead: Bool
    }

    private static func buildFollowSpanKeyframes(
        start: Double,
        end: Double,
        gridTimes: [Double],
        gridZooms: [Double],
        gridAnchors: [ZoomFocusPoint],
        gridCursors: [ZoomFocusPoint],
        hasCursorSamples: Bool,
        discreteWaypoints: [FocusWaypoint],
        lowerZoom: Double,
        upperZoom: Double,
        config: ZoomPlannerConfig
    ) -> [PlannedFollowKeyframe] {
        let startSample = sampleGrid(at: start, gridTimes: gridTimes, gridZooms: gridZooms, gridAnchors: gridAnchors)
        var selected: [PlannedFollowKeyframe] = [
            PlannedFollowKeyframe(time: start, focus: startSample.anchor, zoom: startSample.zoom, isPanLead: false),
        ]

        if hasCursorSamples {
            var lastZoom = startSample.zoom
            var lastAnchor = startSample.anchor
            var lastTime = start
            var panLeadUntil = start
            var lastVertDir = 0
            var lastVertReversalTime = -Double.infinity
            let launchLookSteps = max(1, Int((0.15 / followGridStepSeconds).rounded()))
            let shortLookahead = max(1, Int((0.40 / followGridStepSeconds).rounded()))
            let longLookahead = max(shortLookahead, Int((0.85 / followGridStepSeconds).rounded()))

            func recordVerticalMotion(to targetY: Double, at time: Double) {
                let dy = targetY - lastAnchor.y
                guard abs(dy) >= 0.02 else { return }
                let newDir = dy > 0 ? 1 : -1
                if lastVertDir != 0 && newDir != lastVertDir {
                    lastVertReversalTime = time
                }
                lastVertDir = newDir
            }

            for idx in gridTimes.indices {
                let t = gridTimes[idx]
                guard t > start + 1e-4 && t < end - 1e-4 else { continue }
                guard t >= panLeadUntil - 1e-4 else { continue }

                let z = gridZooms[idx]
                let currentAnchor = gridAnchors[idx]
                let hitFloorOrCeiling = (z <= lowerZoom + 0.005 && lastZoom > lowerZoom + 0.015)
                    || (z >= upperZoom - 0.005 && lastZoom < upperZoom - 0.015)
                let zoomChanged = (abs(z - lastZoom) >= followMinZoomKeyframeDelta || hitFloorOrCeiling)
                    && (t - lastTime) >= followMinZoomKeyframeInterval

                // Anticipate fast cursor launches ONLY once the cursor is about to launch
                // in the direction of `futureTarget`, so stationary edge cursors stay framed
                // while fast cross-screen whips get immediate spring lead.
                let nextCursorIdx = min(gridTimes.count - 1, idx + launchLookSteps)
                let mvX = gridCursors[nextCursorIdx].x - gridCursors[idx].x
                let mvY = gridCursors[nextCursorIdx].y - gridCursors[idx].y
                let launchDist = hypot(mvX, mvY)

                var chosenFutureIdx: Int?
                if launchDist >= 0.04 {
                    for lookSteps in [shortLookahead, longLookahead] {
                        let fIdx = min(gridTimes.count - 1, idx + lookSteps)
                        let fAnchor = gridAnchors[fIdx]
                        let shiftX = fAnchor.x - currentAnchor.x
                        let shiftY = fAnchor.y - currentAnchor.y
                        let shiftDist = hypot(shiftX, shiftY)
                        let aligned = (mvX * shiftX + mvY * shiftY) > 0
                        let alreadyTargeted = lastAnchor.distance(to: fAnchor) < 0.06
                        if shiftDist >= 0.12 && aligned && !alreadyTargeted {
                            chosenFutureIdx = fIdx
                            break
                        }
                    }
                }

                if let futureIdx = chosenFutureIdx {
                    let futureZoom = gridZooms[futureIdx]
                    // Aim toward the destination cursor (clamped to frame) rather than the bare
                    // dead-zone rim so the destination settles well inside the 5% margin.
                    let futureTarget = gridCursors[futureIdx].clamped(forZoomLevel: futureZoom)
                    let dy = futureTarget.y - lastAnchor.y
                    let newVertDir = abs(dy) >= 0.02 ? (dy > 0 ? 1 : -1) : 0
                    let wouldViolateReversalCooldown = newVertDir != 0
                        && lastVertDir != 0
                        && newVertDir != lastVertDir
                        && (t - lastVertReversalTime) < 2.05

                    let arrivalT = min(gridTimes[futureIdx], end - 0.02)
                    if !wouldViolateReversalCooldown,
                       arrivalT > t + 0.12,
                       (t - lastTime) >= 0.20 {
                        recordVerticalMotion(to: futureTarget.y, at: t)
                        selected.append(PlannedFollowKeyframe(time: t, focus: futureTarget, zoom: z, isPanLead: true))
                        selected.append(PlannedFollowKeyframe(time: arrivalT, focus: futureTarget, zoom: futureZoom, isPanLead: false))
                        lastZoom = futureZoom
                        lastAnchor = futureTarget
                        lastTime = arrivalT
                        panLeadUntil = arrivalT
                        continue
                    }
                }

                if zoomChanged {
                    recordVerticalMotion(to: currentAnchor.y, at: t)
                    selected.append(PlannedFollowKeyframe(time: t, focus: currentAnchor, zoom: z, isPanLead: false))
                    lastZoom = z
                    lastAnchor = currentAnchor
                    lastTime = t
                }
            }
        } else {
            // No cursor samples: pan across discrete triggers so synthetic click-only logs still track actions.
            var prevTime = start
            var prevFocus = startSample.anchor
            let chunkWaypoints = discreteWaypoints.filter { $0.time >= start && $0.time <= end }
            let stops = collapseFocalStops(waypoints: chunkWaypoints, threshold: config.keyframePanThreshold)
            for stop in stops.dropFirst() {
                let sampled = sampleGrid(at: stop.time, gridTimes: gridTimes, gridZooms: gridZooms, gridAnchors: gridAnchors)
                let dist = prevFocus.distance(to: stop.centroid)
                let panLead = dist >= config.bigJumpDistance
                    ? max(config.leadInSeconds, bigJumpPanLeadSeconds)
                    : config.leadInSeconds
                let arrivalTime = min(max(stop.time - panLead, prevTime), end)
                selected.append(PlannedFollowKeyframe(time: arrivalTime, focus: stop.centroid, zoom: sampled.zoom, isPanLead: false))
                prevTime = arrivalTime
                prevFocus = stop.centroid
            }
        }

        return selected
    }

    private static func sliceFollowChunkSegment(
        index: Int,
        start: Double,
        end: Double,
        spanKeyframes: [PlannedFollowKeyframe],
        source: ZoomSegment.Source,
        lowerZoom: Double,
        upperZoom: Double
    ) -> ZoomSegment {
        let activeAtStart = spanKeyframes.last(where: { $0.time <= start + 1e-6 })
            ?? spanKeyframes.first
            ?? PlannedFollowKeyframe(time: start, focus: .center, zoom: upperZoom, isPanLead: false)

        var chunkItems: [PlannedFollowKeyframe] = [
            PlannedFollowKeyframe(
                time: start,
                focus: activeAtStart.focus,
                zoom: activeAtStart.zoom,
                isPanLead: activeAtStart.isPanLead
            ),
        ]
        for item in spanKeyframes where item.time > start + 1e-4 && item.time < end - 1e-4 {
            chunkItems.append(item)
        }

        let maxZoom = chunkItems.map(\.zoom).max() ?? upperZoom
        let segmentZoom = min(max((maxZoom * 100.0).rounded() / 100.0, lowerZoom), upperZoom)

        func relativeFactor(for targetZoom: Double) -> Double? {
            guard segmentZoom - targetZoom >= 0.02 else { return nil }
            let raw = targetZoom / segmentZoom
            return ((raw * 1000.0).rounded()) / 1000.0
        }

        let keyframes: [ZoomFocusKeyframe]
        if chunkItems.count <= 1 && !chunkItems[0].isPanLead {
            keyframes = []
        } else {
            keyframes = chunkItems.map { item in
                ZoomFocusKeyframe(
                    time: item.time,
                    focus: item.focus,
                    zoomFactor: relativeFactor(for: item.zoom),
                    isPanEaseOut: item.isPanLead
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
