import CoreGraphics
import Foundation

/// Pure, deterministic timeline editing operations for `RecordingEditProject`.
///
/// Enforces non-overlapping sorted zoom segments, minimum segment/trim durations,
/// clamped zoom/focus values, and preview-tap-to-video coordinate inverse mapping.
nonisolated enum RecordingTimelineEditor {
    static let minSegmentDuration = 0.35
    static let defaultNewSegmentDuration = 2.0
    static let minZoomLevel = 1.1
    static let maxZoomLevel = 3.0
    static let defaultNewSegmentZoomLevel = 1.8

    /// Sorts segments chronologically, clamps bounds/zoom/focus, and eliminates overlaps.
    static func sanitizedSegments(_ segments: [ZoomSegment], totalDuration: Double) -> [ZoomSegment] {
        let safeDuration = max(0.0, totalDuration.isFinite ? totalDuration : 0.0)
        guard safeDuration >= minSegmentDuration else { return [] }

        let sorted = segments.sorted { lhs, rhs in
            if lhs.startTime != rhs.startTime {
                lhs.startTime < rhs.startTime
            } else {
                lhs.endTime < rhs.endTime
            }
        }

        var result: [ZoomSegment] = []
        result.reserveCapacity(sorted.count)

        for var segment in sorted {
            let minStart = result.last?.endTime ?? 0.0
            let start = min(max(segment.startTime, minStart), safeDuration)
            let end = min(max(segment.endTime, start), safeDuration)
            guard (end - start) >= minSegmentDuration else { continue }

            segment.startTime = start
            segment.endTime = end
            segment.zoomLevel = clampedZoomLevel(segment.zoomLevel)
            segment.focus = segment.focus.clampedUnit
            segment.focusKeyframes = sanitizedKeyframes(
                segment.focusKeyframes,
                startTime: start,
                endTime: end
            )
            result.append(segment)
        }

        return result
    }

    /// Moves a segment to `newStartTime` while preserving its duration and avoiding overlap with neighbors.
    static func moveSegment(
        id: UUID,
        toStartTime newStartTime: Double,
        in project: RecordingEditProject,
        totalDuration: Double
    ) -> RecordingEditProject {
        var updated = project
        var segments = sanitizedSegments(project.segments, totalDuration: totalDuration)
        guard let index = segments.firstIndex(where: { $0.id == id }) else {
            return project
        }

        let segment = segments[index]
        let length = max(0.0, segment.endTime - segment.startTime)
        let lowerBound = index > 0 ? segments[index - 1].endTime : 0.0
        let upperEnd = index + 1 < segments.count ? segments[index + 1].startTime : max(0.0, totalDuration)
        let maxStart = max(lowerBound, upperEnd - length)
        let clampedStart = min(max(newStartTime.isFinite ? newStartTime : lowerBound, lowerBound), maxStart)

        let delta = clampedStart - segment.startTime
        let clampedEnd = min(upperEnd, clampedStart + length)
        if clampedStart != segment.startTime || clampedEnd != segment.endTime {
            segments[index].isUserEdited = true
        }
        segments[index].startTime = clampedStart
        if clampedEnd != segments[index].endTime {
            segments[index].isUserEdited = true
        }
        segments[index].endTime = clampedEnd
        if !segments[index].focusKeyframes.isEmpty {
            let shifted = segments[index].focusKeyframes.map { kf in
                ZoomFocusKeyframe(
                    time: kf.time + delta,
                    focus: kf.focus,
                    zoomFactor: kf.zoomFactor,
                    isPanEaseOut: kf.isPanEaseOut
                )
            }
            segments[index].focusKeyframes = sanitizedKeyframes(
                shifted,
                startTime: clampedStart,
                endTime: clampedEnd
            )
        }
        updated.segments = segments
        return updated
    }

    /// Resizes a segment's leading edge while keeping it non-overlapping and >= `minSegmentDuration`.
    static func resizeSegmentStart(
        id: UUID,
        to newStartTime: Double,
        in project: RecordingEditProject,
        totalDuration: Double
    ) -> RecordingEditProject {
        var updated = project
        var segments = sanitizedSegments(project.segments, totalDuration: totalDuration)
        guard let index = segments.firstIndex(where: { $0.id == id }) else {
            return project
        }

        let lowerBound = index > 0 ? segments[index - 1].endTime : 0.0
        let maxStart = max(lowerBound, segments[index].endTime - minSegmentDuration)
        let clampedStart = min(max(newStartTime.isFinite ? newStartTime : lowerBound, lowerBound), maxStart)

        if clampedStart != segments[index].startTime {
            segments[index].isUserEdited = true
        }
        segments[index].startTime = clampedStart
        if !segments[index].focusKeyframes.isEmpty {
            segments[index].focusKeyframes = sanitizedKeyframes(
                segments[index].focusKeyframes,
                startTime: clampedStart,
                endTime: segments[index].endTime
            )
        }
        updated.segments = segments
        return updated
    }

    /// Resizes a segment's trailing edge while keeping it non-overlapping and >= `minSegmentDuration`.
    static func resizeSegmentEnd(
        id: UUID,
        to newEndTime: Double,
        in project: RecordingEditProject,
        totalDuration: Double
    ) -> RecordingEditProject {
        var updated = project
        var segments = sanitizedSegments(project.segments, totalDuration: totalDuration)
        guard let index = segments.firstIndex(where: { $0.id == id }) else {
            return project
        }

        let upperBound = index + 1 < segments.count ? segments[index + 1].startTime : max(0.0, totalDuration)
        let minEnd = min(upperBound, segments[index].startTime + minSegmentDuration)
        let clampedEnd = min(max(newEndTime.isFinite ? newEndTime : upperBound, minEnd), upperBound)

        if clampedEnd != segments[index].endTime {
            segments[index].isUserEdited = true
        }
        segments[index].endTime = clampedEnd
        if !segments[index].focusKeyframes.isEmpty {
            segments[index].focusKeyframes = sanitizedKeyframes(
                segments[index].focusKeyframes,
                startTime: segments[index].startTime,
                endTime: clampedEnd
            )
        }
        updated.segments = segments
        return updated
    }

    /// Returns all non-overlapping free intervals on `0...totalDuration` large enough for a zoom segment.
    static func availableSegmentGaps(
        in project: RecordingEditProject,
        totalDuration: Double
    ) -> [(start: Double, end: Double)] {
        let safeDuration = max(0.0, totalDuration.isFinite ? totalDuration : 0.0)
        guard safeDuration >= minSegmentDuration else { return [] }

        let segments = sanitizedSegments(project.segments, totalDuration: safeDuration)
        var gaps: [(start: Double, end: Double)] = []
        var cursor = 0.0
        for segment in segments {
            if segment.startTime - cursor >= minSegmentDuration {
                gaps.append((cursor, segment.startTime))
            }
            cursor = max(cursor, segment.endTime)
        }
        if safeDuration - cursor >= minSegmentDuration {
            gaps.append((cursor, safeDuration))
        }
        return gaps
    }

    /// True when at least one free gap of `minSegmentDuration` exists on `0...totalDuration`.
    static func hasAvailableSegmentGap(
        in project: RecordingEditProject,
        totalDuration: Double
    ) -> Bool {
        !availableSegmentGaps(in: project, totalDuration: totalDuration).isEmpty
    }

    /// Inserts a manual zoom segment at `playheadTime` (or in the nearest available gap if occupied).
    ///
    /// Returns `insertedSegment == nil` only when no free gap of at least `minSegmentDuration` exists.
    static func addSegment(
        at playheadTime: Double,
        zoomLevel: Double = defaultNewSegmentZoomLevel,
        focus: ZoomFocusPoint = .center,
        preferredDuration: Double = defaultNewSegmentDuration,
        id: UUID = UUID(),
        in project: RecordingEditProject,
        totalDuration: Double
    ) -> (project: RecordingEditProject, insertedSegment: ZoomSegment?) {
        let safeDuration = max(0.0, totalDuration.isFinite ? totalDuration : 0.0)
        guard safeDuration >= minSegmentDuration else {
            return (project, nil)
        }

        let segments = sanitizedSegments(project.segments, totalDuration: safeDuration)
        let targetDuration = max(minSegmentDuration, preferredDuration)
        let clampedPlayhead = min(max(playheadTime.isFinite ? playheadTime : 0.0, 0.0), safeDuration)
        let gaps = availableSegmentGaps(in: project, totalDuration: safeDuration)

        guard !gaps.isEmpty else {
            return (project, nil)
        }

        // Prefer the gap containing `clampedPlayhead`, otherwise the nearest gap after (or before) it.
        let chosenGap: (start: Double, end: Double)
        if let containing = gaps.first(where: { clampedPlayhead >= $0.start && clampedPlayhead <= $0.end }) {
            chosenGap = containing
        } else if let nextAfter = gaps.first(where: { $0.start >= clampedPlayhead }) {
            chosenGap = nextAfter
        } else {
            chosenGap = gaps[gaps.count - 1]
        }

        let gapLength = chosenGap.end - chosenGap.start
        let segmentLength = min(targetDuration, gapLength)
        let desiredStart: Double
        if clampedPlayhead >= chosenGap.start && clampedPlayhead <= chosenGap.end {
            desiredStart = min(max(clampedPlayhead, chosenGap.start), chosenGap.end - segmentLength)
        } else {
            desiredStart = chosenGap.start
        }

        let newSegment = ZoomSegment(
            id: id,
            startTime: desiredStart,
            endTime: desiredStart + segmentLength,
            zoomLevel: clampedZoomLevel(zoomLevel),
            focus: focus.clampedUnit,
            source: .manual
        )

        var updated = project
        updated.segments = sanitizedSegments(segments + [newSegment], totalDuration: safeDuration)
        return (updated, newSegment)
    }

    static func deleteSegment(
        id: UUID,
        in project: RecordingEditProject
    ) -> RecordingEditProject {
        var updated = project
        updated.segments.removeAll { $0.id == id }
        return updated
    }

    static func updateSegmentZoomLevel(
        id: UUID,
        zoomLevel: Double,
        in project: RecordingEditProject
    ) -> RecordingEditProject {
        var updated = project
        guard let index = updated.segments.firstIndex(where: { $0.id == id }) else {
            return project
        }
        let clamped = clampedZoomLevel(zoomLevel)
        guard clamped != updated.segments[index].zoomLevel else { return project }
        updated.segments[index].zoomLevel = clamped
        updated.segments[index].isUserEdited = true
        return updated
    }

    static func updateSegmentFocus(
        id: UUID,
        focus: ZoomFocusPoint,
        in project: RecordingEditProject
    ) -> RecordingEditProject {
        var updated = project
        guard let index = updated.segments.firstIndex(where: { $0.id == id }) else {
            return project
        }
        updated.segments[index].focus = focus.clampedUnit
        updated.segments[index].focusKeyframes = []
        updated.segments[index].source = .manual
        return updated
    }

    /// Keeps only keyframes inside `[startTime, endTime]`, dropping later ones instead of
    /// stacking them at `endTime`, and anchors a keyframe at `startTime` (carrying the last
    /// keyframe before `startTime` or re-timing `inRange[0]` when none lands at `startTime`,
    /// clearing `isPanEaseOut` on the anchored start keyframe).
    private static func sanitizedKeyframes(
        _ keyframes: [ZoomFocusKeyframe],
        startTime: Double,
        endTime: Double
    ) -> [ZoomFocusKeyframe] {
        guard !keyframes.isEmpty else { return [] }
        let sorted = keyframes
            .filter { $0.time.isFinite && $0.focus.x.isFinite && $0.focus.y.isFinite }
            .sorted { $0.time < $1.time }
        guard !sorted.isEmpty else { return [] }

        var lastBeforeStart: ZoomFocusKeyframe?
        var inRange: [ZoomFocusKeyframe] = []
        inRange.reserveCapacity(sorted.count)

        for kf in sorted {
            if kf.time < startTime - 1e-9 {
                lastBeforeStart = kf
            } else if kf.time <= endTime + 1e-9 {
                let clampedTime = min(max(kf.time, startTime), endTime)
                inRange.append(
                    ZoomFocusKeyframe(
                        time: clampedTime,
                        focus: kf.focus.clampedUnit,
                        zoomFactor: kf.zoomFactor,
                        isPanEaseOut: kf.isPanEaseOut
                    )
                )
            }
            // Keyframes past `endTime` are dropped instead of stacking at `endTime`.
        }

        let hasStartKeyframe = inRange.first.map { abs($0.time - startTime) <= 1e-9 } ?? false
        if !hasStartKeyframe {
            if let carry = lastBeforeStart {
                let carried = ZoomFocusKeyframe(
                    time: startTime,
                    focus: carry.focus.clampedUnit,
                    zoomFactor: carry.zoomFactor,
                    isPanEaseOut: false
                )
                inRange.insert(carried, at: 0)
            } else if let first = inRange.first {
                inRange[0] = ZoomFocusKeyframe(
                    time: startTime,
                    focus: first.focus.clampedUnit,
                    zoomFactor: first.zoomFactor,
                    isPanEaseOut: false
                )
            }
        }

        return inRange
    }

    static func setTrimStart(
        _ newStart: Double,
        in project: RecordingEditProject,
        totalDuration: Double
    ) -> RecordingEditProject {
        var updated = project
        updated.trimRange = project.trimRange.movingStart(to: newStart, totalDuration: totalDuration)
        return updated
    }

    static func setTrimEnd(
        _ newEnd: Double,
        in project: RecordingEditProject,
        totalDuration: Double
    ) -> RecordingEditProject {
        var updated = project
        updated.trimRange = project.trimRange.movingEnd(to: newEnd, totalDuration: totalDuration)
        return updated
    }

    static func resetTrim(
        in project: RecordingEditProject,
        totalDuration: Double
    ) -> RecordingEditProject {
        var updated = project
        updated.trimRange = .full(duration: totalDuration)
        return updated
    }

    static func resetAutoSegments(
        eventLog: RecordingEventLog?,
        plannerConfig: ZoomPlannerConfig,
        in project: RecordingEditProject,
        totalDuration: Double
    ) -> RecordingEditProject {
        var updated = project
        let planned: [ZoomSegment] = if let eventLog {
            ZoomPlanner.plan(log: eventLog, config: plannerConfig)
        } else {
            []
        }
        updated.segments = sanitizedSegments(planned, totalDuration: totalDuration)
        return updated
    }

    /// Re-plans auto segments with `plannerConfig` (e.g. after a zoom-style change) while keeping every
    /// manual or user-edited segment; planned segments are clipped to the gaps around kept ones.
    static func replanAutoSegments(
        eventLog: RecordingEventLog?,
        plannerConfig: ZoomPlannerConfig,
        in project: RecordingEditProject,
        totalDuration: Double
    ) -> RecordingEditProject {
        let kept = project.segments.filter(\.isKeptOnReplan).sorted { $0.startTime < $1.startTime }
        let planned: [ZoomSegment] = if let eventLog {
            ZoomPlanner.plan(log: eventLog, config: plannerConfig)
        } else {
            []
        }
        var fresh: [ZoomSegment] = []
        for candidate in planned {
            // Split the candidate into the pieces not covered by kept segments; keyframes are re-clamped by sanitize.
            var pieceStart = candidate.startTime
            var isFirstPiece = true
            func emit(until end: Double) {
                guard end - pieceStart >= minSegmentDuration else { return }
                var piece = candidate
                if !isFirstPiece {
                    piece = ZoomSegment(
                        startTime: pieceStart,
                        endTime: end,
                        zoomLevel: candidate.zoomLevel,
                        focus: candidate.focus(at: pieceStart),
                        focusKeyframes: candidate.focusKeyframes,
                        source: candidate.source
                    )
                }
                piece.startTime = pieceStart
                piece.endTime = end
                fresh.append(piece)
                isFirstPiece = false
            }
            for keptSegment in kept where keptSegment.endTime > pieceStart && keptSegment.startTime < candidate.endTime {
                emit(until: keptSegment.startTime)
                pieceStart = max(pieceStart, keptSegment.endTime)
            }
            emit(until: candidate.endTime)
        }
        // The planner's anti-pump bridging never saw the kept segments, so close short gaps between a new
        // piece and a kept neighbour by stretching the new piece (kept segments never move). This also
        // absorbs leftovers dropped above for being shorter than `minSegmentDuration`.
        let bridgeGap = max(plannerConfig.antiPumpMinGapSeconds, 3.0)
        let keptIDs = Set(kept.map(\.id))
        var merged = (kept + fresh).sorted { $0.startTime < $1.startTime }
        if merged.count > 1 {
            for index in 1..<merged.count {
                let gap = merged[index].startTime - merged[index - 1].endTime
                guard gap > 0, gap < bridgeGap else { continue }
                let previousKept = keptIDs.contains(merged[index - 1].id)
                let nextKept = keptIDs.contains(merged[index].id)
                if previousKept, !nextKept {
                    merged[index].startTime = merged[index - 1].endTime
                } else if nextKept, !previousKept {
                    merged[index - 1].endTime = merged[index].startTime
                }
            }
        }
        var updated = project
        updated.segments = sanitizedSegments(merged, totalDuration: totalDuration)
        return updated
    }

    /// Snaps `time` to the nearest target within `threshold` seconds; returns the matched target or `nil`.
    static func snap(_ time: Double, to targets: [Double], threshold: Double) -> Double? {
        guard threshold > 0, time.isFinite else { return nil }
        let nearest = targets.min { abs($0 - time) < abs($1 - time) }
        guard let nearest, abs(nearest - time) <= threshold else { return nil }
        return nearest
    }

    /// Snaps a moved block of `length` by whichever edge lands closer to a target. Returns the
    /// adjusted start and the target hit, or the unchanged start and `nil`.
    static func snapMove(
        start: Double,
        length: Double,
        to targets: [Double],
        threshold: Double
    ) -> (start: Double, target: Double?) {
        let leading = snap(start, to: targets, threshold: threshold)
        let trailing = snap(start + length, to: targets, threshold: threshold)
        switch (leading, trailing) {
        case let (lead?, trail?):
            return abs(lead - start) <= abs(trail - (start + length)) ? (lead, lead) : (trail - length, trail)
        case let (lead?, nil):
            return (lead, lead)
        case let (nil, trail?):
            return (trail - length, trail)
        case (nil, nil):
            return (start, nil)
        }
    }

    /// Snap targets for timeline drags: 0, duration, playhead, trim edges, and other segments' edges.
    static func snapTargets(
        in project: RecordingEditProject,
        playhead: Double,
        totalDuration: Double,
        excludingSegment excludedID: UUID? = nil
    ) -> [Double] {
        var targets = [0.0, totalDuration, playhead, project.trimRange.startTime, project.trimRange.endTime]
        for segment in project.segments where segment.id != excludedID {
            targets.append(segment.startTime)
            targets.append(segment.endTime)
        }
        return targets
    }

    static func activeSegment(at time: Double, in project: RecordingEditProject) -> ZoomSegment? {
        project.segments.first { $0.contains(time: time) }
    }

    static func clampedZoomLevel(_ zoomLevel: Double) -> Double {
        guard zoomLevel.isFinite else { return defaultNewSegmentZoomLevel }
        return min(max(zoomLevel, minZoomLevel), maxZoomLevel)
    }

    /// Maps a normalized `[0, 1] × [0, 1]` click location inside the rendered video frame back to
    /// normalized source-video coordinates, accounting for the active `cameraRect`.
    static func focusPointFromPreviewTap(
        normalizedPoint: ZoomFocusPoint,
        cameraRect: CameraRect
    ) -> ZoomFocusPoint {
        let clamped = normalizedPoint.clampedUnit
        let mappedX = cameraRect.x + clamped.x * cameraRect.width
        let mappedY = cameraRect.y + clamped.y * cameraRect.height
        return ZoomFocusPoint(x: mappedX, y: mappedY).clampedUnit
    }

    /// Projects a source-video normalized focus point into normalized `[0, 1] × [0, 1]` preview
    /// coordinates through `cameraRect` so a focus reticle aligns with the zoomed video frame.
    static func previewPoint(
        for focus: ZoomFocusPoint,
        cameraRect: CameraRect
    ) -> ZoomFocusPoint {
        let u = cameraRect.width > 0 ? (focus.x - cameraRect.x) / cameraRect.width : 0.5
        let v = cameraRect.height > 0 ? (focus.y - cameraRect.y) / cameraRect.height : 0.5
        return ZoomFocusPoint(x: u, y: v)
    }

    /// Computes the aspect-fitted video display rect inside a preview container of `containerSize`,
    /// taking optional `RecordingFrameStyle` padding into account.
    static func videoContentRect(
        in containerSize: CGSize,
        outputSize: CGSize,
        sourceSize: CGSize,
        frameStyle: RecordingFrameStyle
    ) -> CGRect {
        let containerW = max(1.0, Double(containerSize.width))
        let containerH = max(1.0, Double(containerSize.height))
        let outW = max(1.0, Double(outputSize.width))
        let outH = max(1.0, Double(outputSize.height))

        let outAspect = outW / outH
        let fittedW: Double
        let fittedH: Double
        if containerW / containerH > outAspect {
            fittedH = containerH
            fittedW = containerH * outAspect
        } else {
            fittedW = containerW
            fittedH = containerW / outAspect
        }
        let fittedOriginX = (containerW - fittedW) * 0.5
        let fittedOriginY = (containerH - fittedH) * 0.5
        let fittedRect = CGRect(x: fittedOriginX, y: fittedOriginY, width: fittedW, height: fittedH)

        guard frameStyle.isEnabled else {
            return fittedRect
        }

        let padding = min(max(frameStyle.paddingFraction, 0.0), 0.25)
        let availW = max(1.0, fittedW * (1.0 - padding * 2.0))
        let availH = max(1.0, fittedH * (1.0 - padding * 2.0))
        let srcAspect = max(1.0, Double(sourceSize.width)) / max(1.0, Double(sourceSize.height))

        let innerW: Double
        let innerH: Double
        if availW / availH > srcAspect {
            innerH = availH
            innerW = availH * srcAspect
        } else {
            innerW = availW
            innerH = availW / srcAspect
        }

        let innerX = fittedOriginX + (fittedW - innerW) * 0.5
        let innerY = fittedOriginY + (fittedH - innerH) * 0.5
        return CGRect(x: innerX, y: innerY, width: innerW, height: innerH)
    }
}
