import Foundation

/// Output video codec for auto-zoom recording export.
nonisolated enum RecordingExportCodec: String, CaseIterable, Codable, Identifiable, Sendable {
    case h264
    case hevc

    var id: String { rawValue }

    var title: String {
        switch self {
        case .h264: "H.264"
        case .hevc: "HEVC"
        }
    }

    var summary: String {
        switch self {
        case .h264: "Best compatibility across apps and browsers"
        case .hevc: "Smaller files with modern hardware encoding"
        }
    }
}
