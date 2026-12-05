import Foundation

/// Performs filesystem mutations for Library captures off the main actor while keeping sidecars
/// (`.txt` for images, `.events.json` / `.macsnap-edit.json` for recordings) in sync.
enum LibraryFileOperations {
    nonisolated static let didRenameCaptureNotification = Notification.Name("MacSnap.libraryDidRenameCapture")
    nonisolated static let didTrashCapturesNotification = Notification.Name("MacSnap.libraryDidTrashCaptures")
    nonisolated static let oldURLUserInfoKey = "oldURL"
    nonisolated static let newURLUserInfoKey = "newURL"
    nonisolated static let trashedURLsUserInfoKey = "trashedURLs"

    nonisolated static func sidecarURLs(for captureURL: URL) -> [URL] {
        if RecordingFileNaming.isRecordingFile(captureURL) {
            RecordingFileNaming.allSidecarURLs(for: captureURL)
        } else {
            [captureURL.deletingPathExtension().appendingPathExtension("txt")]
        }
    }

    /// Normalizes a user-entered rename string into a safe filename stem (without the capture's extension).
    nonisolated static func normalizedStem(from rawName: String, preservingExtension ext: String) throws -> String {
        var trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = ".\(ext.lowercased())"
        if !ext.isEmpty, trimmed.lowercased().hasSuffix(suffix) {
            trimmed = String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("."), // hidden files drop out of the Library scan
              !trimmed.contains("/"),
              !trimmed.contains(":"),
              !trimmed.contains("\0") else {
            throw LibraryFileError.invalidRenameName
        }
        return trimmed
    }

    /// Renames a capture file and its sidecars together, refusing collisions and preserving its extension.
    @concurrent
    static func rename(_ item: CaptureItem, to rawName: String) async throws -> CaptureItem {
        let ext = item.url.pathExtension
        let stem = try normalizedStem(from: rawName, preservingExtension: ext)
        let targetFileName = ext.isEmpty ? stem : "\(stem).\(ext)"
        if targetFileName == item.fileName {
            return item
        }

        let fm = FileManager.default
        let folder = item.url.deletingLastPathComponent()
        let destinationURL = folder.appending(path: targetFileName)
        let isCaseOnlyRename = targetFileName.lowercased() == item.fileName.lowercased()

        if !isCaseOnlyRename, fm.fileExists(atPath: destinationURL.path(percentEncoded: false)) {
            throw LibraryFileError.renameDestinationExists(fileName: targetFileName)
        }

        let sourceSidecars = sidecarURLs(for: item.url)
        let destinationSidecars = sidecarURLs(for: destinationURL)
        let sidecarPairs: [(source: URL, destination: URL)] = zip(sourceSidecars, destinationSidecars).filter {
            fm.fileExists(atPath: $0.0.path(percentEncoded: false))
        }

        // Refuse even without a source sidecar: a leftover sidecar would attach to this capture.
        for destinationSidecar in destinationSidecars {
            if !isCaseOnlyRename, fm.fileExists(atPath: destinationSidecar.path(percentEncoded: false)) {
                throw LibraryFileError.renameDestinationExists(fileName: destinationSidecar.lastPathComponent)
            }
        }

        do {
            try fm.moveItem(at: item.url, to: destinationURL)
        } catch {
            throw LibraryFileError.renameFailed(fileName: item.fileName, reason: error.localizedDescription)
        }

        var movedSidecars: [(source: URL, destination: URL)] = []
        for pair in sidecarPairs {
            do {
                try fm.moveItem(at: pair.source, to: pair.destination)
                movedSidecars.append(pair)
            } catch {
                // Roll back the primary file and any already-moved sidecars so disk stays consistent.
                for moved in movedSidecars.reversed() {
                    try? fm.moveItem(at: moved.destination, to: moved.source)
                }
                try? fm.moveItem(at: destinationURL, to: item.url)
                throw LibraryFileError.renameFailed(fileName: item.fileName, reason: error.localizedDescription)
            }
        }

        return item.renamed(to: destinationURL)
    }

    nonisolated static func normalizedTagName(from rawName: String) throws -> String {
        let trimmed = rawName
            .replacing("\n", with: " ")
            .replacing("\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LibraryFileError.invalidTagName
        }
        return trimmed
    }

    /// Adds or removes a Finder tag (`URLResourceValues.tagNames`) on every capture in `items`.
    @concurrent
    static func applyTag(
        _ rawTagName: String,
        adding: Bool,
        to items: [CaptureItem]
    ) async -> (updated: [CaptureItem], errors: [LibraryFileError]) {
        let tagName: String
        do {
            tagName = try normalizedTagName(from: rawTagName)
        } catch let error as LibraryFileError {
            return ([], [error])
        } catch {
            return ([], [.invalidTagName])
        }

        var updated: [CaptureItem] = []
        var errors: [LibraryFileError] = []

        for item in items {
            var nextTags = item.tags
            if adding {
                if !nextTags.contains(tagName) {
                    nextTags.append(tagName)
                }
            } else {
                nextTags.removeAll { $0 == tagName }
            }

            if nextTags == item.tags {
                updated.append(item)
                continue
            }

            do {
                try setTags(nextTags, on: item.url)
                updated.append(item.withTags(nextTags))
            } catch {
                errors.append(.tagUpdateFailed(fileName: item.fileName, reason: error.localizedDescription))
            }
        }

        return (updated, errors)
    }

    private nonisolated static func setTags(_ tags: [String], on url: URL) throws {
        if #available(macOS 26, *) {
            var mutableURL = url
            var values = URLResourceValues()
            values.tagNames = tags
            try mutableURL.setResourceValues(values)
        } else {
            try (url as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
        }
    }

    @concurrent
    static func trash(_ items: [CaptureItem]) async -> (trashed: [TrashedCapture], errors: [LibraryFileError]) {
        let fm = FileManager.default
        var trashed: [TrashedCapture] = []
        var errors: [LibraryFileError] = []

        for item in items {
            let primaryURL = item.url
            let existingSidecars = sidecarURLs(for: primaryURL).filter {
                fm.fileExists(atPath: $0.path(percentEncoded: false))
            }

            let trashedPrimaryURL: URL
            do {
                trashedPrimaryURL = try trashFile(at: primaryURL, fileManager: fm)
            } catch {
                errors.append(.trashFailed(fileName: item.fileName, reason: error.localizedDescription))
                continue
            }

            var trashedSidecars: [TrashedCapture.TrashedSidecar] = []
            var sidecarFailure: Error?
            for sidecar in existingSidecars {
                do {
                    let trashedSidecarURL = try trashFile(at: sidecar, fileManager: fm)
                    trashedSidecars.append(
                        TrashedCapture.TrashedSidecar(originalURL: sidecar, trashedURL: trashedSidecarURL)
                    )
                } catch {
                    sidecarFailure = error
                    break
                }
            }

            if let sidecarFailure {
                for moved in trashedSidecars.reversed() {
                    try? fm.moveItem(at: moved.trashedURL, to: moved.originalURL)
                }
                try? fm.moveItem(at: trashedPrimaryURL, to: primaryURL)
                errors.append(.trashFailed(fileName: item.fileName, reason: sidecarFailure.localizedDescription))
                continue
            }

            trashed.append(
                TrashedCapture(
                    item: item,
                    originalURL: primaryURL,
                    trashedURL: trashedPrimaryURL,
                    sidecars: trashedSidecars
                )
            )
        }

        return (trashed, errors)
    }

    @concurrent
    static func restore(_ captures: [TrashedCapture]) async -> (restored: [TrashedCapture], errors: [LibraryFileError]) {
        let fm = FileManager.default
        var restored: [TrashedCapture] = []
        var errors: [LibraryFileError] = []

        for capture in captures {
            let trashedPath = capture.trashedURL.path(percentEncoded: false)
            let originalPath = capture.originalURL.path(percentEncoded: false)

            guard fm.fileExists(atPath: trashedPath) else {
                errors.append(.restoreSourceMissing(fileName: capture.item.fileName))
                continue
            }
            guard !fm.fileExists(atPath: originalPath) else {
                errors.append(.restoreDestinationExists(fileName: capture.item.fileName))
                continue
            }

            do {
                try fm.moveItem(at: capture.trashedURL, to: capture.originalURL)
            } catch {
                errors.append(.restoreFailed(fileName: capture.item.fileName, reason: error.localizedDescription))
                continue
            }

            var restoredSidecars: [TrashedCapture.TrashedSidecar] = []
            var restoreError: LibraryFileError?
            for sidecar in capture.sidecars {
                guard fm.fileExists(atPath: sidecar.trashedURL.path(percentEncoded: false)) else {
                    continue
                }
                if fm.fileExists(atPath: sidecar.originalURL.path(percentEncoded: false)) {
                    restoreError = .restoreDestinationExists(fileName: sidecar.originalURL.lastPathComponent)
                    break
                }
                do {
                    try fm.moveItem(at: sidecar.trashedURL, to: sidecar.originalURL)
                    restoredSidecars.append(sidecar)
                } catch {
                    restoreError = .restoreFailed(fileName: capture.item.fileName, reason: error.localizedDescription)
                    break
                }
            }

            if let restoreError {
                for moved in restoredSidecars.reversed() {
                    try? fm.moveItem(at: moved.originalURL, to: moved.trashedURL)
                }
                try? fm.moveItem(at: capture.originalURL, to: capture.trashedURL)
                errors.append(restoreError)
                continue
            }

            restored.append(capture)
        }

        return (restored, errors)
    }

    private nonisolated static func trashFile(at url: URL, fileManager: FileManager) throws -> URL {
        var resultingURL: NSURL?
        try fileManager.trashItem(at: url, resultingItemURL: &resultingURL)
        guard let trashedURL = resultingURL as URL? else {
            throw LibraryFileError.trashFailed(
                fileName: url.lastPathComponent,
                reason: "The Trash location could not be determined."
            )
        }
        return trashedURL
    }
}
