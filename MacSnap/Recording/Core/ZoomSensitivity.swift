import Foundation

/// Controls how readily the auto-zoom planner triggers, merges, and holds zoom segments.
nonisolated enum ZoomSensitivity: String, CaseIterable, Codable, Identifiable, Sendable {
    case low
    case medium
    case high

    var id: String { rawValue }

    var title: String {
        switch self {
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        }
    }

    var summary: String {
        switch self {
        case .low: "Zooms only on deliberate clicks with tighter merging"
        case .medium: "Balanced zoom timing for demos and walkthroughs"
        case .high: "Responds quickly to clicks and short typing bursts"
        }
    }
}
