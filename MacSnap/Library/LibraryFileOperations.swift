import Foundation

/// Performs filesystem mutations for Library captures off the main actor while keeping `.txt` sidecars in sync.
enum LibraryFileOperations {
    nonisolated static func sidecarURL(for pngURL: URL) -> URL {
        pngURL.deletingPathExtension().appendingPathExtension("txt")
    }

    /// Normalizes a user-entered rename string into a safe filename stem (without `.png`).
    nonisolated static func normalizedPNGStem(from rawName: String) throws -> String {
        var trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasSuffix(".png") {
            trimmed = String(trimmed.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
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

    /// Renames a capture PNG and its `.txt` sidecar together, refusing collisions and preserving `.png`.
    @concurrent
    static func rename(_ item: CaptureItem, to rawName: String) async throws -> CaptureItem {
        let stem = try normalizedPNGStem(from: rawName)
        let targetFileName = "\(stem).png"
        if targetFileName == item.fileName {
            return item
        }

        let fm = FileManager.default
        let folder = item.url.deletingLastPathComponent()
        let destinationPNG = folder.appending(path: targetFileName)
        let isCaseOnlyRename = targetFileName.lowercased() == item.fileName.lowercased()

        if !isCaseOnlyRename, fm.fileExists(atPath: destinationPNG.path(percentEncoded: false)) {
            throw LibraryFileError.renameDestinationExists(fileName: targetFileName)
        }

        let sourceSidecar = sidecarURL(for: item.url)
        let hasSidecar = fm.fileExists(atPath: sourceSidecar.path(percentEncoded: false))
        let destinationSidecar = sidecarURL(for: destinationPNG)

        // Refuse even without a source sidecar: a leftover X.txt would become this capture's OCR text.
        if !isCaseOnlyRename,
           fm.fileExists(atPath: destinationSidecar.path(percentEncoded: false)) {
            throw LibraryFileError.renameDestinationExists(fileName: destinationSidecar.lastPathComponent)
        }

        do {
            try fm.moveItem(at: item.url, to: destinationPNG)
        } catch {
            throw LibraryFileError.renameFailed(fileName: item.fileName, reason: error.localizedDescription)
        }

        if hasSidecar {
            do {
                try fm.moveItem(at: sourceSidecar, to: destinationSidecar)
            } catch {
                // Roll back the PNG move so search and disk stay consistent.
                try? fm.moveItem(at: destinationPNG, to: item.url)
                throw LibraryFileError.renameFailed(fileName: item.fileName, reason: error.localizedDescription)
            }
        }

        return item.renamed(to: destinationPNG)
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
            let pngURL = item.url
            let sidecar = sidecarURL(for: pngURL)
            let hasSidecar = fm.fileExists(atPath: sidecar.path(percentEncoded: false))

            let trashedPNGURL: URL
            do {
                trashedPNGURL = try trashFile(at: pngURL, fileManager: fm)
            } catch {
                errors.append(.trashFailed(fileName: item.fileName, reason: error.localizedDescription))
                continue
            }

            var trashedSidecarURL: URL?
            if hasSidecar {
                do {
                    trashedSidecarURL = try trashFile(at: sidecar, fileManager: fm)
                } catch {
                    // Roll back the PNG move so the capture and its OCR sidecar don't get split.
                    try? fm.moveItem(at: trashedPNGURL, to: pngURL)
                    errors.append(.trashFailed(fileName: item.fileName, reason: error.localizedDescription))
                    continue
                }
            }

            trashed.append(
                TrashedCapture(
                    item: item,
                    originalURL: pngURL,
                    trashedURL: trashedPNGURL,
                    originalSidecarURL: hasSidecar ? sidecar : nil,
                    trashedSidecarURL: trashedSidecarURL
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

            if let trashedSidecar = capture.trashedSidecarURL,
               let originalSidecar = capture.originalSidecarURL,
               fm.fileExists(atPath: trashedSidecar.path(percentEncoded: false)) {
                let originalSidecarPath = originalSidecar.path(percentEncoded: false)
                if fm.fileExists(atPath: originalSidecarPath) {
                    try? fm.moveItem(at: capture.originalURL, to: capture.trashedURL)
                    errors.append(.restoreDestinationExists(fileName: originalSidecar.lastPathComponent))
                    continue
                }
                do {
                    try fm.moveItem(at: trashedSidecar, to: originalSidecar)
                } catch {
                    try? fm.moveItem(at: capture.originalURL, to: capture.trashedURL)
                    errors.append(.restoreFailed(fileName: capture.item.fileName, reason: error.localizedDescription))
                    continue
                }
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
