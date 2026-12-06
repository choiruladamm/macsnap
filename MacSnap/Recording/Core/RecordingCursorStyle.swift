import Foundation

/// Visual and motion preferences for the redrawn cursor overlay.
nonisolated struct RecordingCursorStyle: Codable, Equatable, Sendable {
    var size: RecordingCursorSize
    var showClickHighlight: Bool
    var hideWhenIdle: Bool
    var idleHideDelaySeconds: Double
    var smoothingEnabled: Bool

    static let `default` = RecordingCursorStyle(
        size: .large,
        showClickHighlight: true,
        hideWhenIdle: true,
        idleHideDelaySeconds: 2.5,
        smoothingEnabled: true
    )
}
