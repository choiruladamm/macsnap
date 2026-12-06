import Foundation

/// User-configurable ScreenCaptureKit display-capture exclusions for clean recordings.
nonisolated struct RecordingCaptureFilterOptions: Equatable, Sendable {
    var hideNotifications = true
    var hideDesktopIcons = false
}
