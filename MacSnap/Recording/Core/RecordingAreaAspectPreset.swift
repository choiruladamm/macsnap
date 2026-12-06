import Foundation

/// Aspect-ratio presets offered in the adjustable recording area selection bar.
nonisolated enum RecordingAreaAspectPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case free
    case widescreen16x9
    case standard4x3
    case square1x1
    case vertical9x16

    var id: String { rawValue }

    var title: String {
        switch self {
        case .free: "Free"
        case .widescreen16x9: "16:9"
        case .standard4x3: "4:3"
        case .square1x1: "1:1"
        case .vertical9x16: "9:16"
        }
    }

    /// Width / height ratio when locked, or `nil` for freeform selection.
    var ratio: Double? {
        switch self {
        case .free: nil
        case .widescreen16x9: 16.0 / 9.0
        case .standard4x3: 4.0 / 3.0
        case .square1x1: 1.0
        case .vertical9x16: 9.0 / 16.0
        }
    }
}
