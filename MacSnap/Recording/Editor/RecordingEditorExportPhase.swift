import Foundation

/// Lifecycle state of an active MP4 or GIF export triggered from the Recording Editor.
enum RecordingEditorExportPhase: Equatable {
    case idle
    case exporting(progress: Double, format: RecordingExportFormat)
    case completed(RecordingExportResult, format: RecordingExportFormat)
    case eventLogError(String)
    case failed(String)

    var isExporting: Bool {
        if case .exporting = self {
            true
        } else {
            false
        }
    }
}
