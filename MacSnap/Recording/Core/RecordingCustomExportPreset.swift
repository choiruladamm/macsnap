import Foundation

/// A user-saved, named set of export settings.
nonisolated struct RecordingCustomExportPreset: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var name: String
    var format: RecordingExportFormat
    var renderConfig: RecordingExportConfig
    var gifConfig: RecordingGIFExportConfig

    init(
        id: UUID = UUID(),
        name: String,
        format: RecordingExportFormat,
        renderConfig: RecordingExportConfig,
        gifConfig: RecordingGIFExportConfig = .default
    ) {
        self.id = id
        self.name = name
        self.format = format
        self.renderConfig = renderConfig
        self.gifConfig = gifConfig
    }

    func resolve(source: RecordingExportSourceInfo) -> RecordingExportPresetPlan {
        switch format {
        case .mp4:
            .mp4(renderConfig: renderConfig, source: source)
        case .gif:
            .gif(renderConfig: renderConfig, gifConfig: gifConfig, source: source)
        }
    }
}
