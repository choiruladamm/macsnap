import Foundation
import OSLog

enum SaveFolder {
    static let didChangeNotification = Notification.Name("com.choiruladamm.macsnap.saveFolderDidChange")

    static let defaultURL = URL.picturesDirectory
        .appending(path: "MacSnap", directoryHint: .isDirectory)
        .standardizedFileURL

    static var defaultDisplayPath: String {
        displayPath(for: defaultURL)
    }

    static var url: URL {
        SaveFolderStore.shared.url
    }

    static var displayPath: String {
        displayPath(for: url)
    }

    private static let logger = Logger(subsystem: "com.choiruladamm.macsnap", category: "save-folder")

    static func displayPath(for url: URL) -> String {
        (url.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath
    }

    static func isDefault(_ url: URL) -> Bool {
        url.resolvingSymlinksInPath().standardizedFileURL == defaultURL.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Validates that a custom folder already exists, is a directory, and is writable.
    static func validateCustomFolder(_ url: URL) -> SaveFolderValidationError? {
        let path = url.path(percentEncoded: false)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            return .missing
        }
        guard isDirectory.boolValue else {
            return .notADirectory
        }

        let values = try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey, .isWritableKey])
        if values?.volumeIsReadOnly == true || values?.isWritable == false {
            return .notWritable
        }
        guard FileManager.default.isWritableFile(atPath: path) else {
            return .notWritable
        }
        return nil
    }

    static func ensureExists() {
        SaveFolderStore.shared.refresh(postNotification: false)
    }

    static func ensureDefaultDirectoryExists() {
        do {
            try FileManager.default.createDirectory(at: defaultURL, withIntermediateDirectories: true)
        } catch {
            logger.error("Could not create default save folder at \(defaultURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Re-validates the active save folder (falling back with a user-facing notice if needed) and returns it.
    static func resolveURL() -> URL {
        SaveFolderStore.shared.refresh(postNotification: true)
        return SaveFolderStore.shared.url
    }

    /// Resolves and validates the save folder right before writing a capture.
    static func prepareForCapture() -> URL {
        let resolved = resolveURL()
        if isDefault(resolved) {
            ensureDefaultDirectoryExists()
        }
        return resolved
    }

    /// Returns the most recently modified PNG in the active save folder, if any.
    static func latestCapture() -> URL? {
        let folder = resolveURL()
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: .skipsHiddenFiles
        ) else {
            return nil
        }

        return files
            .filter { $0.pathExtension.lowercased() == "png" }
            .max { lhs, rhs in
                let lhsDate = modificationDate(of: lhs)
                let rhsDate = modificationDate(of: rhs)
                if lhsDate != rhsDate {
                    return lhsDate < rhsDate
                }
                return lhs.lastPathComponent < rhs.lastPathComponent
            }
    }

    private static func modificationDate(of url: URL) -> Date {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
        return values?.contentModificationDate ?? values?.creationDate ?? .distantPast
    }
}
