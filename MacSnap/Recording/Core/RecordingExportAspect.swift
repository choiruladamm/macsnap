import Foundation

/// Output framing that crops the recording to a fixed aspect ratio (Social preset reframing).
nonisolated enum RecordingExportAspect: String, CaseIterable, Codable, Identifiable, Sendable {
    case wide16x9
    case square1x1

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wide16x9: "16:9"
        case .square1x1: "1:1"
        }
    }

    /// Width divided by height.
    var ratio: Double {
        switch self {
        case .wide16x9: 16.0 / 9.0
        case .square1x1: 1.0
        }
    }
}
