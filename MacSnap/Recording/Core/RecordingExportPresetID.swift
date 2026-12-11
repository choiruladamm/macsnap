import Foundation

/// Identifies a built-in or custom preset (e.g. the last one used).
nonisolated enum RecordingExportPresetID: Codable, Hashable, Sendable {
    case builtIn(RecordingExportPreset)
    case custom(UUID)
}
