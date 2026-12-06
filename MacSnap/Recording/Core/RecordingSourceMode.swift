import Foundation

/// Capture source selected for a screen recording session.
nonisolated enum RecordingSourceMode: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case area
    case window
    case screen

    var title: String {
        switch self {
        case .area: "Area"
        case .window: "Window"
        case .screen: "Screen"
        }
    }
}
