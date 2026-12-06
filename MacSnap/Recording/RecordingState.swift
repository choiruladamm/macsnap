import Foundation

/// Lifecycle states for the screen recording coordinator.
enum RecordingState: Equatable {
    case idle
    case selecting(RecordingSourceMode)
    case countdown(remaining: Int, mode: RecordingSourceMode)
    case starting(RecordingSourceMode)
    case recording(startedAt: Date, mode: RecordingSourceMode)
    case paused(startedAt: Date, mode: RecordingSourceMode)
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

    var isPaused: Bool {
        if case .paused = self { true } else { false }
    }

    /// A take exists on disk: frames are being written, or writing is paused.
    var isCapturing: Bool {
        isRecording || isPaused
    }

    /// Stop Recording hotkey is live from the countdown until the file starts saving.
    var acceptsStopHotkey: Bool {
        switch self {
        case .countdown, .starting, .recording, .paused: true
        case .idle, .selecting, .stopping: false
        }
    }
}
