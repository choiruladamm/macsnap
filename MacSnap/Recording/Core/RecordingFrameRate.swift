import Foundation

/// Target capture frame rate for screen recordings.
nonisolated enum RecordingFrameRate: Int, Codable, Equatable, Hashable, Sendable, CaseIterable, Identifiable {
    case fps30 = 30
    case fps60 = 60

    var id: Int { rawValue }

    var title: String {
        "\(rawValue) fps"
    }
}
