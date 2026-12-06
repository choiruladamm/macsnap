import Foundation

/// Curated system-inspired background presets for the F8c Style panel.
nonisolated enum RecordingFrameBackgroundPreset: String, CaseIterable, Identifiable, Sendable {
    case slate
    case ocean
    case indigo
    case sunrise
    case emerald
    case charcoal
    case studioLight

    var id: String { rawValue }

    var title: String {
        switch self {
        case .slate: "Slate"
        case .ocean: "Ocean"
        case .indigo: "Indigo"
        case .sunrise: "Sunrise"
        case .emerald: "Emerald"
        case .charcoal: "Charcoal"
        case .studioLight: "Studio Light"
        }
    }

    var background: RecordingFrameStyle.Background {
        switch self {
        case .slate:
            .systemSlate
        case .ocean:
            .gradient(
                topLeading: RecordingFrameStyle.RGBAColor(red: 0.16, green: 0.42, blue: 0.88),
                bottomTrailing: RecordingFrameStyle.RGBAColor(red: 0.10, green: 0.22, blue: 0.56)
            )
        case .indigo:
            .gradient(
                topLeading: RecordingFrameStyle.RGBAColor(red: 0.25, green: 0.22, blue: 0.62),
                bottomTrailing: RecordingFrameStyle.RGBAColor(red: 0.12, green: 0.10, blue: 0.30)
            )
        case .sunrise:
            .gradient(
                topLeading: RecordingFrameStyle.RGBAColor(red: 0.88, green: 0.42, blue: 0.32),
                bottomTrailing: RecordingFrameStyle.RGBAColor(red: 0.42, green: 0.20, blue: 0.48)
            )
        case .emerald:
            .gradient(
                topLeading: RecordingFrameStyle.RGBAColor(red: 0.10, green: 0.48, blue: 0.42),
                bottomTrailing: RecordingFrameStyle.RGBAColor(red: 0.06, green: 0.22, blue: 0.26)
            )
        case .charcoal:
            .solid(RecordingFrameStyle.RGBAColor(red: 0.11, green: 0.12, blue: 0.14))
        case .studioLight:
            .solid(RecordingFrameStyle.RGBAColor(red: 0.92, green: 0.93, blue: 0.95))
        }
    }

    static func matching(_ background: RecordingFrameStyle.Background) -> RecordingFrameBackgroundPreset? {
        allCases.first { $0.background == background }
    }
}
