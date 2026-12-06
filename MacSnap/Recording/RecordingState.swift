import Foundation

/// Lifecycle states for the screen recording coordinator.
enum RecordingState: Equatable {
    case idle
    case selecting(RecordingSourceMode)
    case countdown(remaining: Int, mode: RecordingSourceMode)
    case starting(RecordingSourceMode)
    case recording(startedAt: Date, mode: RecordingSourceMode)
    case stopping

    var isIdle: Bool {
        self == .idle
    }

    var isActive: Bool {
        !isIdle
    }

    var isStarting: Bool {
        if case .starting = self { true } else { false }
    }

    var isRecording: Bool {
        if case .recording = self { true } else { false }
    }

    /// Stop Recording hotkey is live from the countdown until the file starts saving.
    var acceptsStopHotkey: Bool {
        switch self {
        case .countdown, .starting, .recording: true
        case .idle, .selecting, .stopping: false
        }
    }
}
