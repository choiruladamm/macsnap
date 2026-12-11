import CoreGraphics
import Foundation

/// Errors raised while decoding a persisted `RecordingEventLog`.
nonisolated enum RecordingEventLogError: LocalizedError, Equatable, Sendable {
    case unsupportedSchemaVersion(found: Int, maxSupported: Int)

    var errorDescription: String? {
        switch self {
        case let .unsupportedSchemaVersion(found, maxSupported):
            "Unsupported recording event log schema version \(found) (maximum supported: \(maxSupported))."
        }
    }
}

/// Versioned sidecar event log written alongside every F8a raw recording (`<name>.events.json`).
///
/// ## Schema v1 (`schemaVersion == 1`)
///
/// Designed as the immutable input contract for F8b (auto-zoom camera + cursor redraw) and F8c (editor):
/// - **Timeline**: Every timestamp `t` is measured in **seconds on the video timeline**, anchored so
///   `t == 0.0` corresponds to the presentation timestamp of the first recorded video frame.
/// - **Coordinate space**: Every `(x, y)` coordinate in `cursorSamples` and `events` is in **video pixels**
///   with origin `(0, 0)` at the **top-left** of the encoded video frame and `(video.width, video.height)`
///   at the bottom-right. `inside` indicates whether the pointer was within the recorded video bounds.
/// - **Source geometry**: `source.initialGeometry` and `geometryUpdates` record the source rectangle
///   and display bounds in global CoreGraphics display points (top-left primary origin)
///   plus the display's backing `scaleFactor`. Window recordings emit additional snapshots whenever
///   the recorded window moves or resizes.
/// - **Privacy guarantee**: Keyboard timing events (`InputEvent.keyDown(t:)`) store **only** the
///   video-timeline timestamp `t`. When the user explicitly enables "Show keyboard shortcuts in
///   recordings", `shortcutEvents` stores display-only glyphs for `⌘`/`⌃` combos, navigation/F-keys,
///   and modified Delete keys; plain typing, `⌥`-only character keys, bare Delete, raw key codes,
///   and Secure Event Input are never captured or persisted.
/// - **Element-aware framing (#130)**: when Accessibility is already granted, `elementFrames` holds the
///   frame and role of the element under each `mouseDown` and `caretBounds` the focused text caret while
///   typing, both in video pixels. Only frames, a fixed role vocabulary and timestamps are stored: never
///   titles, values, labels or text. Both are optional and omitted when empty; older readers ignore them.
nonisolated struct RecordingEventLog: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let createdAt: Date
    let videoFileName: String
    let source: SourceMetadata
    let video: VideoMetadata
    let audio: AudioMetadata
    let keyTimingEnabled: Bool
    let cursorSamples: [CursorSample]
    let events: [InputEvent]
    let geometryUpdates: [SourceGeometrySnapshot]
    /// Optional display-only keyboard shortcuts (`nil` and omitted from JSON when the setting is off).
    let shortcutEvents: [ShortcutEvent]?
    /// Optional (#130): element under each `mouseDown`, matched to it by `t`.
    let elementFrames: [ElementFrame]?
    /// Optional (#130): caret/selection bounds of the focused text element while typing.
    let caretBounds: [CaretBounds]?
    /// Optional (#130): cost of the Accessibility queries behind `elementFrames` / `caretBounds`.
    let accessibilityTiming: AccessibilityTiming?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case createdAt
        case videoFileName
        case source
        case video
        case audio
        case keyTimingEnabled
        case cursorSamples
        case events
        case geometryUpdates
        case shortcutEvents
        case elementFrames
        case caretBounds
        case accessibilityTiming
    }

    init(
        schemaVersion: Int = RecordingEventLog.currentSchemaVersion,
        createdAt: Date,
        videoFileName: String,
        source: SourceMetadata,
        video: VideoMetadata,
        audio: AudioMetadata,
        keyTimingEnabled: Bool,
        cursorSamples: [CursorSample],
        events: [InputEvent],
        geometryUpdates: [SourceGeometrySnapshot],
        shortcutEvents: [ShortcutEvent]? = nil,
        elementFrames: [ElementFrame]? = nil,
        caretBounds: [CaretBounds]? = nil,
        accessibilityTiming: AccessibilityTiming? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.createdAt = createdAt
        self.videoFileName = videoFileName
        self.source = source
        self.video = video
        self.audio = audio
        self.keyTimingEnabled = keyTimingEnabled
        self.cursorSamples = cursorSamples
        self.events = events
        self.geometryUpdates = geometryUpdates
        self.shortcutEvents = shortcutEvents
        self.elementFrames = elementFrames
        self.caretBounds = caretBounds
        self.accessibilityTiming = accessibilityTiming
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion >= 1, schemaVersion <= Self.currentSchemaVersion else {
            throw RecordingEventLogError.unsupportedSchemaVersion(
                found: schemaVersion,
                maxSupported: Self.currentSchemaVersion
            )
        }
        self.schemaVersion = schemaVersion
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.videoFileName = try container.decode(String.self, forKey: .videoFileName)
        self.source = try container.decode(SourceMetadata.self, forKey: .source)
        self.video = try container.decode(VideoMetadata.self, forKey: .video)
        self.audio = try container.decode(AudioMetadata.self, forKey: .audio)
        self.keyTimingEnabled = try container.decode(Bool.self, forKey: .keyTimingEnabled)
        self.cursorSamples = try container.decode([CursorSample].self, forKey: .cursorSamples)
        self.events = try container.decode([InputEvent].self, forKey: .events)
        self.geometryUpdates = try container.decode([SourceGeometrySnapshot].self, forKey: .geometryUpdates)
        self.shortcutEvents = try container.decodeIfPresent([ShortcutEvent].self, forKey: .shortcutEvents)
        // Optional extras: a malformed or future entry drops the field, never the whole log.
        self.elementFrames = (try? container.decodeIfPresent([ElementFrame].self, forKey: .elementFrames)) ?? nil
        self.caretBounds = (try? container.decodeIfPresent([CaretBounds].self, forKey: .caretBounds)) ?? nil
        self.accessibilityTiming = (try? container.decodeIfPresent(AccessibilityTiming.self, forKey: .accessibilityTiming)) ?? nil
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    func encodeJSON() throws -> Data {
        try Self.makeEncoder().encode(self)
    }

    static func decodeJSON(_ data: Data) throws -> RecordingEventLog {
        try makeDecoder().decode(RecordingEventLog.self, from: data)
    }
}

extension RecordingEventLog {
    /// Axis-aligned rectangle stored with Double precision for clean JSON serialization.
    nonisolated struct EventRect: Codable, Equatable, Sendable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double

        init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }

        init(_ rect: CGRect) {
            self.x = Double(rect.origin.x)
            self.y = Double(rect.origin.y)
            self.width = Double(rect.size.width)
            self.height = Double(rect.size.height)
        }

        var cgRect: CGRect {
            CGRect(x: x, y: y, width: width, height: height)
        }
    }

    /// Snapshot of the recorded source geometry in global CoreGraphics display points (top-left primary origin).
    nonisolated struct SourceGeometrySnapshot: Codable, Equatable, Sendable {
        let t: Double
        let sourceRect: EventRect
        let displayBounds: EventRect
        let scaleFactor: Double
    }

    nonisolated struct SourceMetadata: Codable, Equatable, Sendable {
        let mode: RecordingSourceMode
        let displayID: UInt32
        let windowID: UInt32?
        let windowTitle: String?
        let applicationName: String?
        let initialGeometry: SourceGeometrySnapshot
    }

    nonisolated struct VideoMetadata: Codable, Equatable, Sendable {
        let width: Int
        let height: Int
        let targetFrameRate: Int
        let duration: Double
        let scaleFactor: Double
        let showsSystemCursor: Bool
    }

    nonisolated struct AudioMetadata: Codable, Equatable, Sendable {
        let systemAudioCaptured: Bool
        let microphoneRequested: Bool
        let microphoneCaptured: Bool
    }

    /// ~60 Hz pointer position sample mapped into video pixel coordinates (top-left origin).
    nonisolated struct CursorSample: Codable, Equatable, Sendable {
        let t: Double
        let x: Double
        let y: Double
        let inside: Bool
    }

    /// Opt-in display-only keyboard shortcut recorded on the video timeline (e.g. `"⌘C"`, `"⇧⌘4"`).
    /// Never stores raw key codes or plain typing.
    nonisolated struct ShortcutEvent: Codable, Equatable, Sendable {
        let t: Double
        let display: String
    }

    /// Fixed role vocabulary for `ElementFrame` (#130). The app's own role string never reaches the log;
    /// unknown roles are stored as `other`.
    nonisolated enum ElementRole: String, Codable, CaseIterable, Sendable {
        case button
        case checkBox
        case radioButton
        case popUpButton
        case menuItem
        case link
        case textField
        case textArea
        case slider
        case tab
        case cell
        case image
        case staticText
        case other

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = ElementRole(rawValue: raw) ?? .other
        }

        /// Maps an Accessibility role (`kAXRoleAttribute`, e.g. `"AXButton"`) onto the fixed vocabulary.
        init(axRole: String?) {
            self = switch axRole {
            case "AXButton": .button
            case "AXCheckBox": .checkBox
            case "AXRadioButton": .radioButton
            case "AXPopUpButton", "AXMenuButton", "AXComboBox": .popUpButton
            case "AXMenuItem", "AXMenuBarItem": .menuItem
            case "AXLink": .link
            case "AXTextField", "AXSearchField": .textField
            case "AXTextArea": .textArea
            case "AXSlider", "AXIncrementor": .slider
            case "AXTab", "AXTabButton": .tab
            case "AXCell", "AXRow": .cell
            case "AXImage": .image
            case "AXStaticText": .staticText
            default: .other
            }
        }
    }

    /// Frame (video pixels) and role of the element under a `mouseDown` at the same `t` (#130).
    nonisolated struct ElementFrame: Codable, Equatable, Sendable {
        let t: Double
        let frame: EventRect
        let role: ElementRole
    }

    /// Caret or selection bounds (video pixels) of the focused text element while typing (#130).
    nonisolated struct CaretBounds: Codable, Equatable, Sendable {
        let t: Double
        let frame: EventRect
    }

    /// Accessibility query cost for one recording (#130). Queries run off the main thread; `mainThreadSeconds`
    /// is what the event monitor spent on the main thread handing them off.
    nonisolated struct AccessibilityTiming: Codable, Equatable, Sendable {
        var queryCount: Int
        var failedCount: Int
        var skippedCount: Int
        var totalQuerySeconds: Double
        var maxQuerySeconds: Double
        var mainThreadSeconds: Double

        static let zero = AccessibilityTiming(
            queryCount: 0, failedCount: 0, skippedCount: 0,
            totalQuerySeconds: 0, maxQuerySeconds: 0, mainThreadSeconds: 0
        )
    }

    nonisolated enum MouseButton: String, Codable, Equatable, Sendable {
        case left
        case right
        case other
    }

    /// Discrete input event aligned to the video timeline.
    ///
    /// Encoded as flat discriminated JSON objects using `"type"`:
    /// - `{"type":"mouseDown","t":...,"x":...,"y":...,"button":"left","clickCount":1,"inside":true}`
    /// - `{"type":"mouseUp","t":...,"x":...,"y":...,"button":"left","inside":true}`
    /// - `{"type":"scroll","t":...,"x":...,"y":...,"deltaX":...,"deltaY":...,"isPrecise":true,"inside":true}`
    /// - `{"type":"keyDown","t":...}` (timing only — never stores characters or key codes)
    nonisolated enum InputEvent: Equatable, Sendable {
        case mouseDown(t: Double, x: Double, y: Double, button: MouseButton, clickCount: Int, inside: Bool)
        case mouseUp(t: Double, x: Double, y: Double, button: MouseButton, inside: Bool)
        case scroll(t: Double, x: Double, y: Double, deltaX: Double, deltaY: Double, isPrecise: Bool, inside: Bool)
        case keyDown(t: Double)

        var timestamp: Double {
            switch self {
            case let .mouseDown(t, _, _, _, _, _),
                 let .mouseUp(t, _, _, _, _),
                 let .scroll(t, _, _, _, _, _, _),
                 let .keyDown(t):
                t
            }
        }
    }
}

extension RecordingEventLog.InputEvent: Codable {
    private enum EventKind: String, Codable {
        case mouseDown
        case mouseUp
        case scroll
        case keyDown
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case t
        case x
        case y
        case button
        case clickCount
        case deltaX
        case deltaY
        case isPrecise
        case inside
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(EventKind.self, forKey: .type)
        let t = try container.decode(Double.self, forKey: .t)

        switch kind {
        case .mouseDown:
            self = .mouseDown(
                t: t,
                x: try container.decode(Double.self, forKey: .x),
                y: try container.decode(Double.self, forKey: .y),
                button: try container.decode(RecordingEventLog.MouseButton.self, forKey: .button),
                clickCount: try container.decode(Int.self, forKey: .clickCount),
                inside: try container.decode(Bool.self, forKey: .inside)
            )
        case .mouseUp:
            self = .mouseUp(
                t: t,
                x: try container.decode(Double.self, forKey: .x),
                y: try container.decode(Double.self, forKey: .y),
                button: try container.decode(RecordingEventLog.MouseButton.self, forKey: .button),
                inside: try container.decode(Bool.self, forKey: .inside)
            )
        case .scroll:
            self = .scroll(
                t: t,
                x: try container.decode(Double.self, forKey: .x),
                y: try container.decode(Double.self, forKey: .y),
                deltaX: try container.decode(Double.self, forKey: .deltaX),
                deltaY: try container.decode(Double.self, forKey: .deltaY),
                isPrecise: try container.decode(Bool.self, forKey: .isPrecise),
                inside: try container.decode(Bool.self, forKey: .inside)
            )
        case .keyDown:
            self = .keyDown(t: t)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .mouseDown(t, x, y, button, clickCount, inside):
            try container.encode(EventKind.mouseDown, forKey: .type)
            try container.encode(t, forKey: .t)
            try container.encode(x, forKey: .x)
            try container.encode(y, forKey: .y)
            try container.encode(button, forKey: .button)
            try container.encode(clickCount, forKey: .clickCount)
            try container.encode(inside, forKey: .inside)
        case let .mouseUp(t, x, y, button, inside):
            try container.encode(EventKind.mouseUp, forKey: .type)
            try container.encode(t, forKey: .t)
            try container.encode(x, forKey: .x)
            try container.encode(y, forKey: .y)
            try container.encode(button, forKey: .button)
            try container.encode(inside, forKey: .inside)
        case let .scroll(t, x, y, deltaX, deltaY, isPrecise, inside):
            try container.encode(EventKind.scroll, forKey: .type)
            try container.encode(t, forKey: .t)
            try container.encode(x, forKey: .x)
            try container.encode(y, forKey: .y)
            try container.encode(deltaX, forKey: .deltaX)
            try container.encode(deltaY, forKey: .deltaY)
            try container.encode(isPrecise, forKey: .isPrecise)
            try container.encode(inside, forKey: .inside)
        case let .keyDown(t):
            try container.encode(EventKind.keyDown, forKey: .type)
            try container.encode(t, forKey: .t)
        }
    }
}
