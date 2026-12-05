import Foundation

/// User-facing errors raised by Library file management actions.
nonisolated enum LibraryFileError: LocalizedError, Sendable {
    case trashFailed(fileName: String, reason: String)
    case restoreSourceMissing(fileName: String)
    case restoreDestinationExists(fileName: String)
    case restoreFailed(fileName: String, reason: String)

    var errorDescription: String? {
        switch self {
        case let .trashFailed(fileName, reason):
            "Couldn’t move “\(fileName)” to the Trash: \(reason)"
        case let .restoreSourceMissing(fileName):
            "Couldn’t restore “\(fileName)” because it is no longer in the Trash."
        case let .restoreDestinationExists(fileName):
            "Couldn’t restore “\(fileName)” because a file with that name already exists."
        case let .restoreFailed(fileName, reason):
            "Couldn’t restore “\(fileName)”: \(reason)"
        }
    }
}
