import Foundation

/// Pure, deterministic planner converting an F8a `RecordingEventLog` into non-overlapping `ZoomSegment`s.
///
/// Rules implemented:
/// - Inside-frame clicks trigger zoom (default 1.8×) centered on the click and clamped to frame bounds.
/// - Clicks occurring within `clusterMergeWindowSeconds` and within `clusterMergeDistance` merge into
///   one continuous segment with a combined focus point.
/// - Typing bursts (`keyDown` timing events) extend an active click segment or create a `.typing`
///   segment focused on the most recent click / cursor caret area.
/// - After `idleZoomOutSeconds` (~1.5 s) with no triggering activity, the segment ends so the camera
///   zooms back out.
/// - Segments shorter than `minSegmentDurationSeconds` (e.g. a click right before recording stops,
///   or a sliver truncated by a distant click) are discarded to prevent flicker.
/// - Segment UUIDs are derived deterministically from segment content so repeated runs produce
///   identical output while still providing stable `UUID` identities for F8c editing.
nonisolated enum ZoomPlanner {
    private struct ActionTrigger {
        let startTime: Double
        let endTime: Double
        let focus: ZoomFocusPoint
        let source: ZoomSegment.Source
    }

    private struct MutableCluster {
        var startTime: Double
        var lastActivityTime: Double
        var endTime: Double
        var focusSumX: Double
        var focusSumY: Double
        var focusWeight: Double
        var source: ZoomSegment.Source

        var centroid: ZoomFocusPoint {
            guard focusWeight > 0 else { return .center }
            return ZoomFocusPoint(x: focusSumX / focusWeight, y: focusSumY / focusWeight).clampedUnit
        }
    }

    static func plan(
        log: RecordingEventLog,
        config: ZoomPlannerConfig = .default
    ) -> [ZoomSegment] {
        let width = Double(log.video.width)
        let height = Double(log.video.height)
        let duration = max(0.0, log.video.duration)
        guard width > 0, height > 0, duration > 0, config.zoomLevel > 1.0 else {
            return []
        }

        let triggers = extractTriggers(
            events: log.events,
            cursorSamples: log.cursorSamples,
            videoWidth: width,
            videoHeight: height,
            duration: duration,
            config: config
        )
        guard !triggers.isEmpty else { return [] }

        var clusters: [MutableCluster] = []
        for trigger in triggers {
            let candidateStart = max(0.0, trigger.startTime - config.leadInSeconds)
            let candidateEnd = min(duration, trigger.endTime + config.idleZoomOutSeconds)

            if var last = clusters.last {
                let timeGap = trigger.startTime - last.lastActivityTime
                let distance = last.centroid.distance(to: trigger.focus)
                let shouldMergeByProximity = timeGap <= config.clusterMergeWindowSeconds
                    && distance <= config.clusterMergeDistance
                let shouldExtendWithTyping = trigger.source == .typing
                    && timeGap <= config.clusterMergeWindowSeconds

                if shouldMergeByProximity || shouldExtendWithTyping {
                    last.lastActivityTime = max(last.lastActivityTime, trigger.endTime)
                    last.endTime = max(last.endTime, candidateEnd)
                    // Keep typing bursts anchored to the existing click focus unless the cluster was pure typing.
                    if trigger.source != .typing || last.source == .typing {
                        last.focusSumX += trigger.focus.x
                        last.focusSumY += trigger.focus.y
                        last.focusWeight += 1.0
                    }
                    clusters[clusters.count - 1] = last
                    continue
                }

                // Non-merging trigger while previous segment hasn't ended yet: cleanly end previous segment
                // before the new one starts so segments remain strictly non-overlapping for F8c editing.
                if last.endTime > candidateStart {
                    last.endTime = candidateStart
                    clusters[clusters.count - 1] = last
                }
            }

            clusters.append(
                MutableCluster(
                    startTime: candidateStart,
                    lastActivityTime: trigger.endTime,
                    endTime: candidateEnd,
                    focusSumX: trigger.focus.x,
                    focusSumY: trigger.focus.y,
                    focusWeight: 1.0,
                    source: trigger.source
                )
            )
        }

        var segments: [ZoomSegment] = []
        segments.reserveCapacity(clusters.count)

        for cluster in clusters {
            let start = min(max(cluster.startTime, 0.0), duration)
            let end = min(max(cluster.endTime, start), duration)
            guard (end - start) >= config.minSegmentDurationSeconds else {
                continue
            }

            let clampedFocus = cluster.centroid.clamped(forZoomLevel: config.zoomLevel)
            let id = deterministicUUID(
                index: segments.count,
                startTime: start,
                endTime: end,
                zoomLevel: config.zoomLevel,
                focus: clampedFocus
            )
            segments.append(
                ZoomSegment(
                    id: id,
                    startTime: start,
                    endTime: end,
                    zoomLevel: config.zoomLevel,
                    focus: clampedFocus,
                    source: cluster.source
                )
            )
        }

        return segments
    }

    private static func extractTriggers(
        events: [RecordingEventLog.InputEvent],
        cursorSamples: [RecordingEventLog.CursorSample],
        videoWidth: Double,
        videoHeight: Double,
        duration: Double,
        config: ZoomPlannerConfig
    ) -> [ActionTrigger] {
        let sortedEvents = events.sorted { $0.timestamp < $1.timestamp }
        let sortedSamples = cursorSamples.sorted { $0.t < $1.t }

        var clicks: [(t: Double, focus: ZoomFocusPoint)] = []
        var keyTimes: [Double] = []

        for event in sortedEvents {
            switch event {
            case let .mouseDown(t, x, y, _, _, inside):
                guard inside, t >= 0, t <= duration else { continue }
                let focus = ZoomFocusPoint(pixelX: x, pixelY: y, videoWidth: videoWidth, videoHeight: videoHeight)
                clicks.append((t: t, focus: focus))
            case let .keyDown(t):
                guard t >= 0, t <= duration else { continue }
                keyTimes.append(t)
            case .mouseUp, .scroll:
                break
            }
        }

        var triggers: [ActionTrigger] = clicks.map { click in
            ActionTrigger(
                startTime: click.t,
                endTime: click.t,
                focus: click.focus,
                source: .click
            )
        }

        // Group keyDown timestamps into typing bursts.
        let bursts = extractTypingBursts(keyTimes: keyTimes, maxGap: config.typingBurstMaxGapSeconds)
        for burst in bursts where burst.count >= config.typingBurstMinKeyCount {
            let focus = resolveTypingFocus(
                at: burst.start,
                clicks: clicks,
                cursorSamples: sortedSamples,
                videoWidth: videoWidth,
                videoHeight: videoHeight,
                lookbackSeconds: config.typingCaretLookbackSeconds
            )
            triggers.append(
                ActionTrigger(
                    startTime: burst.start,
                    endTime: burst.end,
                    focus: focus,
                    source: .typing
                )
            )
        }

        triggers.sort { lhs, rhs in
            if lhs.startTime != rhs.startTime {
                return lhs.startTime < rhs.startTime
            }
            // Prefer clicks before typing at the exact same timestamp.
            if lhs.source != rhs.source {
                return lhs.source == .click
            }
            return lhs.endTime < rhs.endTime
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
        cursorSamples: [RecordingEventLog.CursorSample],
        videoWidth: Double,
        videoHeight: Double,
        lookbackSeconds: Double
    ) -> ZoomFocusPoint {
        if let recentClick = clicks.last(where: { $0.t <= time && (time - $0.t) <= lookbackSeconds }) {
            return recentClick.focus
        }
        if let recentSample = cursorSamples.last(where: { $0.t <= time && $0.inside }) {
            return ZoomFocusPoint(
                pixelX: recentSample.x,
                pixelY: recentSample.y,
                videoWidth: videoWidth,
                videoHeight: videoHeight
            )
        }
        if let firstInside = cursorSamples.first(where: { $0.inside }) {
            return ZoomFocusPoint(
                pixelX: firstInside.x,
                pixelY: firstInside.y,
                videoWidth: videoWidth,
                videoHeight: videoHeight
            )
        }
        return .center
    }

    /// Generates a deterministic RFC-4122-shaped UUID using 128-bit FNV-1a mixing.
    private static func deterministicUUID(
        index: Int,
        startTime: Double,
        endTime: Double,
        zoomLevel: Double,
        focus: ZoomFocusPoint
    ) -> UUID {
        let payload = "\(index)|\(Int((startTime * 1000).rounded()))|\(Int((endTime * 1000).rounded()))|\(Int((zoomLevel * 1000).rounded()))|\(Int((focus.x * 10000).rounded()))|\(Int((focus.y * 10000).rounded()))"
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
