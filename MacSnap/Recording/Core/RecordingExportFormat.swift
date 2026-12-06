import Foundation

/// Output container format selectable in the F8c Recording Editor export sheet.
nonisolated enum RecordingExportFormat: String, CaseIterable, Codable, Identifiable, Sendable {
    case mp4
    case gif

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mp4: "MP4 Video"
        case .gif: "Animated GIF"
        }
    }

    var shortTitle: String {
        switch self {
        case .mp4: "MP4"
        case .gif: "GIF"
        }
    }

    var systemImage: String {
        switch self {
        case .mp4: "film"
        case .gif: "photo.on.rectangle.angled"
        }
    }
}
