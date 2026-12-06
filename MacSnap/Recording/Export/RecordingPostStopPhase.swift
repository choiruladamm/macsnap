import Foundation

/// Lifecycle phase for the post-recording auto-zoom export panel.
enum RecordingPostStopPhase: Equatable {
    case ready
    case exporting(progress: Double)
    case completed(RecordingExportResult)
    case eventLogError(String)
    case failed(String)

    var isExporting: Bool {
        if case .exporting = self { true } else { false }
    }

    var isEventLogError: Bool {
        if case .eventLogError = self { true } else { false }
    }
}
