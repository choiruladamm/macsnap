import Foundation

/// Evaluated free-space status for the recording save volume.
nonisolated enum RecordingDiskSpaceStatus: Equatable, Sendable {
    case sufficient
    case low(availableBytes: Int64)
    case critical(availableBytes: Int64)

    var showsWarning: Bool {
        switch self {
        case .sufficient: false
        case .low, .critical: true
        }
    }

    var shouldStopRecording: Bool {
        if case .critical = self { true } else { false }
    }

    var availableBytes: Int64? {
        switch self {
        case .sufficient: nil
        case let .low(bytes), let .critical(bytes): bytes
        }
    }

    var formattedAvailableSpace: String? {
        availableBytes.map { $0.formatted(.byteCount(style: .file)) }
    }
}
