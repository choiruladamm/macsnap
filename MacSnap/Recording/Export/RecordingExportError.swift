import Foundation

/// Errors thrown during auto-zoom video export.
nonisolated enum RecordingExportError: LocalizedError, Equatable, Sendable {
    case masterFileMissing(URL)
    case eventLogUnreadable(URL, reason: String)
    case eventLogUnsupportedSchemaVersion(found: Int, maxSupported: Int)
    case gifDurationExceedsLimit(duration: Double, maxDuration: Double)
    case exportSessionCreationFailed(String)
    case exportFailed(String)
    case cancelled

    var isEventLogError: Bool {
        switch self {
        case .eventLogUnreadable, .eventLogUnsupportedSchemaVersion:
            true
        case .masterFileMissing, .gifDurationExceedsLimit, .exportSessionCreationFailed, .exportFailed, .cancelled:
            false
        }
    }

    /// "The data isn’t in the correct format." → "the data isn’t in the correct format"
    private static func eventLogUnreadableDescription(reason: String) -> String {
        let stripped = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = stripped.hasSuffix(".") ? String(stripped.dropLast()) : stripped
        let fragment = trimmed.prefix(1).lowercased() + trimmed.dropFirst()
        return fragment.isEmpty
            ? "Cursor and zoom data couldn’t be read."
            : "Cursor and zoom data couldn’t be read: \(fragment)."
    }

    var errorDescription: String? {
        switch self {
        case let .masterFileMissing(url):
            "Recording file not found: \(url.lastPathComponent)"
        case let .eventLogUnreadable(_, reason):
            Self.eventLogUnreadableDescription(reason: reason)
        case let .eventLogUnsupportedSchemaVersion(found, maxSupported):
            "Cursor and zoom data uses a newer format (v\(found); this version of MacSnap supports up to v\(maxSupported))."
        case let .gifDurationExceedsLimit(duration, maxDuration):
            "GIF export is limited to \(Int(maxDuration.rounded(.down))) seconds at this frame rate (trimmed clip is \(Int(duration.rounded(.up))) seconds). Trim the clip shorter or lower the frame rate."
        case let .exportSessionCreationFailed(preset):
            "Could not initialize video exporter (\(preset))."
        case let .exportFailed(message):
            "Export failed: \(message)"
        case .cancelled:
            "Export was cancelled."
        }
    }
}
