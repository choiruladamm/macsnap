import Foundation

/// Selects how `ZoomPlanner` decides when and how to zoom during a recording.
nonisolated enum ZoomStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case follow
    case clicks

    var id: String { rawValue }

    var title: String {
        switch self {
        case .follow: "Follow cursor"
        case .clicks: "Clicks only"
        }
    }

    var subtitle: String {
        switch self {
        case .follow: "Follows your cursor while active and zooms out when idle."
        case .clicks: "Zooms only on clicks, drags, scrolls, typing, and deliberate hovers."
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self = ZoomStyle(rawValue: raw) ?? .follow
    }
}
