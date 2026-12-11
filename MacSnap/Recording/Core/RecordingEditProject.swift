import Foundation

/// Versioned, non-destructive edit project stored as `<name>.macsnap-edit.json` next to a master recording.
///
/// The raw master `.mp4` and `.events.json` are never mutated; reopening a recording restores
/// edited zoom segments, trim handles, style settings, and export preferences from this file.
nonisolated struct RecordingEditProject: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var updatedAt: Date
    var autoZoomEnabled: Bool
    var segments: [ZoomSegment]
    var trimRange: RecordingTrimRange
    var cursorStyle: RecordingCursorStyle
    var frameStyle: RecordingFrameStyle
    var exportCodec: RecordingExportCodec
    var exportResolution: RecordingExportResolution
    var gifConfig: RecordingGIFExportConfig
    /// Per-recording auto-zoom style; `nil` follows the global Settings value (files saved before #50).
    var zoomStyle: ZoomStyle?
    /// Per-recording Clicks only sensitivity; `nil` follows the global Settings value.
    var zoomSensitivity: ZoomSensitivity?
    /// Per-recording toggle to show or hide recorded keyboard shortcuts on export and preview.
    var showKeyboardShortcuts: Bool

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case updatedAt
        case autoZoomEnabled
        case segments
        case trimRange
        case cursorStyle
        case frameStyle
        case exportCodec
        case exportResolution
        case gifConfig
        case zoomStyle
        case zoomSensitivity
        case showKeyboardShortcuts
    }

    init(
        schemaVersion: Int = currentSchemaVersion,
        updatedAt: Date = .now,
        autoZoomEnabled: Bool = true,
        segments: [ZoomSegment] = [],
        trimRange: RecordingTrimRange,
        cursorStyle: RecordingCursorStyle = .default,
        frameStyle: RecordingFrameStyle = .none,
        exportCodec: RecordingExportCodec = .h264,
        exportResolution: RecordingExportResolution = .source,
        gifConfig: RecordingGIFExportConfig = .default,
        zoomStyle: ZoomStyle? = nil,
        zoomSensitivity: ZoomSensitivity? = nil,
        showKeyboardShortcuts: Bool = true
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.autoZoomEnabled = autoZoomEnabled
        self.segments = segments
        self.trimRange = trimRange
        self.cursorStyle = cursorStyle
        self.frameStyle = frameStyle
        self.exportCodec = exportCodec
        self.exportResolution = exportResolution
        self.gifConfig = gifConfig
        self.zoomStyle = zoomStyle
        self.zoomSensitivity = zoomSensitivity
        self.showKeyboardShortcuts = showKeyboardShortcuts
    }

    /// Creates an initial edit project from an optional F8a event log and default export config.
    static func initial(
        duration: Double,
        eventLog: RecordingEventLog?,
        defaultConfig: RecordingExportConfig = .default,
        outcomes: [ZoomActionOutcome] = [],
        updatedAt: Date = .now
    ) -> RecordingEditProject {
        let plannedSegments: [ZoomSegment] = if let eventLog {
            ZoomPlanner.plan(log: eventLog, config: defaultConfig.plannerConfig, outcomes: outcomes)
        } else {
            []
        }

        let sanitized = RecordingTimelineEditor.sanitizedSegments(plannedSegments, totalDuration: duration)
        return RecordingEditProject(
            schemaVersion: currentSchemaVersion,
            updatedAt: updatedAt,
            autoZoomEnabled: defaultConfig.autoZoomEnabled,
            segments: sanitized,
            trimRange: .full(duration: duration),
            cursorStyle: defaultConfig.cursorStyle,
            frameStyle: defaultConfig.frameStyle,
            exportCodec: defaultConfig.codec,
            exportResolution: defaultConfig.resolution,
            gifConfig: .default,
            showKeyboardShortcuts: defaultConfig.showKeyboardShortcuts
        )
    }

    /// Decodes v1 project files and migrates legacy v0 (unversioned / minimal) payloads into v1.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0

        guard decodedVersion >= 0, decodedVersion <= Self.currentSchemaVersion else {
            throw RecordingEditProjectError.unsupportedSchemaVersion(decodedVersion)
        }

        // Migrate v0/legacy payloads into currentSchemaVersion by filling missing optional fields with defaults.
        self.schemaVersion = Self.currentSchemaVersion
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date(timeIntervalSince1970: 0)
        self.autoZoomEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoZoomEnabled) ?? true
        self.segments = try container.decodeIfPresent([ZoomSegment].self, forKey: .segments) ?? []
        self.trimRange = try container.decodeIfPresent(RecordingTrimRange.self, forKey: .trimRange)
            ?? RecordingTrimRange(startTime: 0.0, endTime: 0.0)
        self.cursorStyle = try container.decodeIfPresent(RecordingCursorStyle.self, forKey: .cursorStyle) ?? .default
        self.frameStyle = try container.decodeIfPresent(RecordingFrameStyle.self, forKey: .frameStyle) ?? .none
        self.exportCodec = try container.decodeIfPresent(RecordingExportCodec.self, forKey: .exportCodec) ?? .h264
        self.exportResolution = try container.decodeIfPresent(RecordingExportResolution.self, forKey: .exportResolution) ?? .source
        self.gifConfig = try container.decodeIfPresent(RecordingGIFExportConfig.self, forKey: .gifConfig) ?? .default
        self.zoomStyle = try container.decodeIfPresent(ZoomStyle.self, forKey: .zoomStyle)
        self.zoomSensitivity = try container.decodeIfPresent(ZoomSensitivity.self, forKey: .zoomSensitivity)
        self.showKeyboardShortcuts = try container.decodeIfPresent(Bool.self, forKey: .showKeyboardShortcuts) ?? true
    }

    /// Resolves the planner config for this recording: per-project style/sensitivity override the global `base`.
    func plannerConfig(base: ZoomPlannerConfig) -> ZoomPlannerConfig {
        guard zoomStyle != nil || zoomSensitivity != nil else { return base }
        return .forSensitivity(
            zoomSensitivity ?? base.sensitivity,
            zoomLevel: base.zoomLevel,
            style: zoomStyle ?? base.style
        )
    }

    /// Returns a copy whose segments and trim range are clamped to `totalDuration`.
    func clamped(to totalDuration: Double) -> RecordingEditProject {
        var copy = self
        copy.segments = RecordingTimelineEditor.sanitizedSegments(segments, totalDuration: totalDuration)
        if trimRange.endTime <= 0, totalDuration > 0 {
            copy.trimRange = .full(duration: totalDuration)
        } else {
            copy.trimRange = trimRange.clamped(to: totalDuration)
        }
        return copy
    }

    /// Converts project settings into the F8b `RecordingExportConfig` shared by live preview and export.
    func exportConfig(plannerConfig: ZoomPlannerConfig = .default) -> RecordingExportConfig {
        RecordingExportConfig(
            codec: exportCodec,
            resolution: exportResolution,
            autoZoomEnabled: autoZoomEnabled,
            plannerConfig: plannerConfig,
            cursorStyle: cursorStyle,
            frameStyle: frameStyle,
            showKeyboardShortcuts: showKeyboardShortcuts
        )
    }

    func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    static func decodeJSON(_ data: Data) throws -> RecordingEditProject {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(RecordingEditProject.self, from: data)
    }

    func saveAtomically(to url: URL) throws {
        let data = try encodeJSON()
        try data.write(to: url, options: .atomic)
    }

    static func load(from url: URL) throws -> RecordingEditProject {
        let data = try Data(contentsOf: url)
        return try decodeJSON(data)
    }

    /// Result of reading a `.macsnap-edit.json` sidecar that may not exist.
    nonisolated enum SidecarLoadResult: Sendable {
        case loaded(RecordingEditProject)
        case missing
        case unreadable(String)
    }

    /// Reads the edit project at `url`, telling a missing file apart from an unreadable one.
    static func loadSidecar(at url: URL) -> SidecarLoadResult {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return .missing }
        do {
            return .loaded(try load(from: url))
        } catch let error as RecordingEditProjectError {
            return .unreadable(error.localizedDescription)
        } catch {
            return .unreadable("Saved edit project couldn’t be read (\(error.localizedDescription)).")
        }
    }
}
