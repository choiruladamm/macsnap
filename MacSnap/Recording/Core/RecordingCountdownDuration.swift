import Foundation

/// Countdown delay before a screen recording starts.
nonisolated enum RecordingCountdownDuration: Int, CaseIterable, Codable, Identifiable, Sendable {
    case off = 0
    case three = 3
    case five = 5
    case ten = 10

    var id: Int { rawValue }

    var seconds: Int { rawValue }

    var isEnabled: Bool {
        self != .off
    }

    var shortTitle: String {
        switch self {
        case .off: "Off"
        case .three: "3 s"
        case .five: "5 s"
        case .ten: "10 s"
        }
    }

    var title: String {
        switch self {
        case .off: "Off"
        case .three: "3 seconds"
        case .five: "5 seconds"
        case .ten: "10 seconds"
        }
    }

    /// Maps an arbitrary stored integer or legacy boolean to a supported duration.
    static func resolve(storedSeconds: Int?, legacyEnabled: Bool?) -> RecordingCountdownDuration {
        if let storedSeconds, let duration = RecordingCountdownDuration(rawValue: storedSeconds) {
            return duration
        }
        if let legacyEnabled {
            return legacyEnabled ? .three : .off
        }
        return .three
    }
}
