import Foundation

/// Identifies a built-in or custom preset (e.g. the last one used).
///
/// Saved format: synthesized `Codable` encodes the case name as the key (`{"builtIn":{"_0":"social"}}`,
/// `{"custom":{"_0":"<uuid>"}}`), and `RecordingExportPreset` raw values are stored too. Renaming a
/// case or a raw value breaks stored presets; add a custom `init(from:)` before doing either.
nonisolated enum RecordingExportPresetID: Codable, Hashable, Sendable {
    case builtIn(RecordingExportPreset)
    case custom(UUID)
}
