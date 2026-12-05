import Foundation

/// Errors thrown during auto-zoom video export.
nonisolated enum RecordingExportError: LocalizedError, Sendable {
    case masterFileMissing(URL)
    case exportSessionCreationFailed(String)
    case exportFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case let .masterFileMissing(url):
            "Recording file not found: \(url.lastPathComponent)"
        case let .exportSessionCreationFailed(preset):
            "Could not initialize video exporter (\(preset))."
        case let .exportFailed(message):
            "Export failed: \(message)"
        case .cancelled:
            "Export was cancelled."
        }
    }
}
