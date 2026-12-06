import Foundation

/// Errors thrown while decoding or persisting a `<name>.macsnap-edit.json` recording project file.
nonisolated enum RecordingEditProjectError: LocalizedError, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)

    var errorDescription: String? {
        switch self {
        case let .unsupportedSchemaVersion(version):
            "This edit project uses unsupported schema version \(version)."
        }
    }
}
