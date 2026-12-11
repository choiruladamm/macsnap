import Foundation

/// JSON-encodable list of custom presets plus the last-used preset. Pure value: the caller decides
/// where the encoded data lives.
nonisolated struct RecordingExportPresetStore: Codable, Equatable, Sendable {
    static let maxNameLength = 60

    var customPresets: [RecordingCustomExportPreset] = []
    var lastUsedPresetID: RecordingExportPresetID?

    init(customPresets: [RecordingCustomExportPreset] = [], lastUsedPresetID: RecordingExportPresetID? = nil) {
        self.customPresets = customPresets
        self.lastUsedPresetID = lastUsedPresetID
    }

    /// Last-used preset, falling back to `.original` when none was used or its custom preset is gone.
    var effectiveLastUsedPresetID: RecordingExportPresetID {
        switch lastUsedPresetID {
        case let .custom(id)? where preset(id: id) != nil:
            .custom(id)
        case let .builtIn(preset)?:
            .builtIn(preset)
        default:
            .builtIn(.original)
        }
    }

    func preset(id: UUID) -> RecordingCustomExportPreset? {
        customPresets.first { $0.id == id }
    }

    /// Saves settings under `name` (trimmed, at most `maxNameLength` characters). A preset with the same
    /// name (case-insensitive) is overwritten in place and keeps its id. Returns `nil` for a blank name.
    @discardableResult
    mutating func save(
        name: String,
        format: RecordingExportFormat,
        renderConfig: RecordingExportConfig,
        gifConfig: RecordingGIFExportConfig = .default
    ) -> RecordingCustomExportPreset? {
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxNameLength))
        guard !trimmed.isEmpty else { return nil }

        if let index = customPresets.firstIndex(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            customPresets[index].name = trimmed
            customPresets[index].format = format
            customPresets[index].renderConfig = renderConfig
            customPresets[index].gifConfig = gifConfig
            return customPresets[index]
        }
        let preset = RecordingCustomExportPreset(
            name: trimmed,
            format: format,
            renderConfig: renderConfig,
            gifConfig: gifConfig
        )
        customPresets.append(preset)
        return preset
    }

    mutating func remove(id: UUID) {
        customPresets.removeAll { $0.id == id }
        if lastUsedPresetID == .custom(id) {
            lastUsedPresetID = nil
        }
    }

    mutating func markUsed(_ id: RecordingExportPresetID) {
        lastUsedPresetID = id
    }

    func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    static func decode(fromJSON data: Data) throws -> RecordingExportPresetStore {
        try JSONDecoder().decode(RecordingExportPresetStore.self, from: data)
    }
}
