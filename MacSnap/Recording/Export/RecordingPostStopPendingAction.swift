import Foundation

/// Action that would interrupt a running export and requires user confirmation before proceeding.
enum RecordingPostStopPendingAction: Equatable, Sendable {
    case dismiss
    case cancelExport
    case keepOriginal
    case openInEditor
    case moveToTrash

    /// Whether the user can choose to let the running export finish in the background instead of stopping it.
    var supportsBackgroundCompletion: Bool {
        self == .dismiss
    }

    var promptTitle: String {
        switch self {
        case .dismiss:
            "Export still running"
        case .cancelExport:
            "Stop this export?"
        case .keepOriginal:
            "Stop export and keep original?"
        case .openInEditor:
            "Stop export and open Editor?"
        case .moveToTrash:
            "Stop export and move to Trash?"
        }
    }

    var promptDetail: String {
        switch self {
        case .dismiss:
            "Stop it, or let it finish in the background."
        case .cancelExport, .keepOriginal, .openInEditor:
            "Progress so far will be discarded."
        case .moveToTrash:
            "The recording and its sidecars will be moved to Trash."
        }
    }

    var confirmButtonTitle: String {
        switch self {
        case .dismiss, .cancelExport, .keepOriginal:
            "Stop Export"
        case .openInEditor:
            "Stop & Edit"
        case .moveToTrash:
            "Stop & Trash"
        }
    }

    var cancelButtonTitle: String {
        switch self {
        case .dismiss:
            "Keep Open"
        case .cancelExport, .keepOriginal, .openInEditor, .moveToTrash:
            "Keep Exporting"
        }
    }
}
