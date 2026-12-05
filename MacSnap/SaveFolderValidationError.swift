import Foundation

/// Validation failures for a user-selected custom save folder.
enum SaveFolderValidationError: Equatable, Sendable {
    case missing
    case notADirectory
    case notWritable

    var reasonPhrase: String {
        switch self {
        case .missing:
            "it no longer exists"
        case .notADirectory:
            "it isn’t a folder"
        case .notWritable:
            "it isn’t writable"
        }
    }
}
