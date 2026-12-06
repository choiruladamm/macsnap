import Foundation

/// A single auto-generated or user-edited zoom span on the video timeline.
///
/// Designed as a stable, `Codable` model shared by F8b auto-zoom planning and F8c timeline editing.
/// Multi-point sessions store timed `focusKeyframes` inside one segment; legacy v1 project files
/// without `focusKeyframes` decode cleanly with an empty array.
nonisolated struct ZoomSegment: Codable, Equatable, Identifiable, Sendable {
    nonisolated enum Source: String, Codable, Equatable, Sendable {
        case click
        case typing
        case dwell
        case scroll
        case drag
        case manual

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            self = Source(rawValue: raw) ?? .click
        }
    }

    let id: UUID
    var startTime: Double
    var endTime: Double
    var zoomLevel: Double
    var focus: ZoomFocusPoint
    var focusKeyframes: [ZoomFocusKeyframe]
    var source: Source
    /// True once the user moved, resized, or re-leveled an auto segment; style re-planning keeps it.
    var isUserEdited: Bool

    /// Manual and user-edited segments survive a zoom-style re-plan.
    var isKeptOnReplan: Bool {
        source == .manual || isUserEdited
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case startTime
        case endTime
        case zoomLevel
        case focus
        case focusKeyframes
        case source
        case isUserEdited
    }

    init(
        id: UUID = UUID(),
        startTime: Double,
        endTime: Double,
        zoomLevel: Double,
        focus: ZoomFocusPoint,
        focusKeyframes: [ZoomFocusKeyframe] = [],
        source: Source = .click,
        isUserEdited: Bool = false
    ) {
        let safeStart = startTime.isFinite ? startTime : 0.0
        let safeEnd = endTime.isFinite ? max(safeStart, endTime) : safeStart
        let safeZoom = zoomLevel.isFinite ? max(1.0, zoomLevel) : 1.0
        self.id = id
        self.startTime = safeStart
        self.endTime = safeEnd
        self.zoomLevel = safeZoom
        self.focus = focus
        self.focusKeyframes = Self.sortedKeyframes(focusKeyframes)
        self.source = source
        self.isUserEdited = isUserEdited
    }

    private static func sortedKeyframes(_ keyframes: [ZoomFocusKeyframe]) -> [ZoomFocusKeyframe] {
        guard keyframes.count > 1 else { return keyframes }
        var isSorted = true
        for index in 1..<keyframes.count {
            let prev = keyframes[index - 1].time
            let curr = keyframes[index].time
            if prev.isFinite && curr.isFinite {
                if prev > curr {
                    isSorted = false
                    break
                }
            } else if !prev.isFinite && curr.isFinite {
                isSorted = false
                break
            }
        }
        if isSorted { return keyframes }
        return keyframes
            .enumerated()
            .sorted { lhs, rhs in
                let lt = lhs.element.time
                let rt = rhs.element.time
                if lt.isFinite && rt.isFinite {
                    if lt != rt { return lt < rt }
                } else if lt.isFinite != rt.isFinite {
                    return lt.isFinite
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let startTime = try container.decode(Double.self, forKey: .startTime)
        let endTime = try container.decode(Double.self, forKey: .endTime)
        let zoomLevel = try container.decode(Double.self, forKey: .zoomLevel)
        let focus = try container.decode(ZoomFocusPoint.self, forKey: .focus)
        let focusKeyframes = try container.decodeIfPresent([ZoomFocusKeyframe].self, forKey: .focusKeyframes) ?? []
        let source = try container.decode(Source.self, forKey: .source)
        let isUserEdited = try container.decodeIfPresent(Bool.self, forKey: .isUserEdited) ?? false
        self.init(
            id: id,
            startTime: startTime,
            endTime: endTime,
            zoomLevel: zoomLevel,
            focus: focus,
            focusKeyframes: focusKeyframes,
            source: source,
            isUserEdited: isUserEdited
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(startTime, forKey: .startTime)
        try container.encode(endTime, forKey: .endTime)
        try container.encode(zoomLevel, forKey: .zoomLevel)
        try container.encode(focus, forKey: .focus)
        if !focusKeyframes.isEmpty {
            try container.encode(focusKeyframes, forKey: .focusKeyframes)
        }
        try container.encode(source, forKey: .source)
        if isUserEdited {
            try container.encode(isUserEdited, forKey: .isUserEdited)
        }
    }

    func contains(time: Double) -> Bool {
        time >= startTime && time <= endTime
    }

    /// Returns the active keyframe index at `time`, or `nil` when `focusKeyframes` is empty.
    func activeKeyframeIndex(at time: Double) -> Int? {
        guard !focusKeyframes.isEmpty else { return nil }
        var active = 0
        for index in 1..<focusKeyframes.count where focusKeyframes[index].time <= time {
            active = index
        }
        return active
    }

    /// Returns the planned focal target at `time`, falling back to `focus` for single-point segments.
    func focus(at time: Double) -> ZoomFocusPoint {
        guard let index = activeKeyframeIndex(at: time) else {
            return focus
        }
        return focusKeyframes[index].focus
    }

    /// Returns the planned zoom level at `time`, respecting any keyframe-level relative `zoomFactor`.
    func targetZoomLevel(at time: Double) -> Double {
        guard let index = activeKeyframeIndex(at: time),
              let factor = focusKeyframes[index].zoomFactor,
              factor.isFinite else {
            return zoomLevel
        }
        let clampedFactor = min(max(factor, 0.1), 1.0)
        return max(1.0, zoomLevel * clampedFactor)
    }
}
