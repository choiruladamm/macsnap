import Foundation

/// Immutable state snapshot rendered by `RecordingToolbarView`.
nonisolated struct RecordingToolbarState: Equatable, Sendable {
    var mode: RecordingSourceMode = .area
    var isMicrophoneEnabled = false
    var microphoneAvailability: RecordingMicrophoneAvailability = .available
    var microphoneLevel = 0.0
    var selectedMicrophoneDeviceID: String?
    var availableMicrophones: [RecordingAudioInputDevice] = []
    var isSystemAudioEnabled = true
    var countdownDuration: RecordingCountdownDuration = .three
    var zoomStyle: ZoomStyle = .follow
    var showRecordingControls = true
    var hideNotifications = true
    var hideDesktopIcons = false
    var showKeyboardShortcuts = false
    var diskSpaceStatus: RecordingDiskSpaceStatus = .sufficient
    /// The toolbar panel is the key window, so Esc and Return reach it. Tooltips only name those keys then.
    var isKeyboardFocused = true
}
