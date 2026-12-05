import Foundation

/// Configurable size multiplier for the redrawn vector cursor in exported recordings.
nonisolated enum RecordingCursorSize: String, CaseIterable, Codable, Identifiable, Sendable {
    case normal
    case large
    case extraLarge

    var id: String { rawValue }

    var title: String {
        switch self {
        case .normal: "Normal"
        case .large: "Large"
        case .extraLarge: "Extra Large"
        }
    }

    var scaleMultiplier: Double {
        switch self {
        case .normal: 1.0
        case .large: 1.4
        case .extraLarge: 1.85
        }
    }
}
