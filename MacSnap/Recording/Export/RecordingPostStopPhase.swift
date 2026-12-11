import Foundation

/// Lifecycle phase for the post-recording auto-zoom export panel.
enum RecordingPostStopPhase: Equatable {
    case ready
    case exporting(progress: Double)
    case completed(RecordingExportResult)
    case eventLogError(String)
    case failed(String)

    /// The phase without its payload, so export progress ticks don't count as a phase change.
    enum Kind: Equatable {
        case ready, exporting, completed, eventLogError, failed
    }

    var kind: Kind {
        switch self {
        case .ready: .ready
        case .exporting: .exporting
        case .completed: .completed
        case .eventLogError: .eventLogError
        case .failed: .failed
        }
    }

    var isExporting: Bool {
        if case .exporting = self { true } else { false }
    }

    var isEventLogError: Bool {
        if case .eventLogError = self { true } else { false }
    }
}
