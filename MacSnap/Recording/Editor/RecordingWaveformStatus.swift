import Foundation

/// Display state of the editor timeline's audio waveform track.
enum RecordingWaveformStatus: Equatable, Sendable {
    case noAudio
    case loading
    case unavailable
    case loaded
}
