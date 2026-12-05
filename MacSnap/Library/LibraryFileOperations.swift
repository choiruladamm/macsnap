import Foundation

/// Performs filesystem mutations for Library captures off the main actor while keeping `.txt` sidecars in sync.
enum LibraryFileOperations {
    nonisolated static func sidecarURL(for pngURL: URL) -> URL {
        pngURL.deletingPathExtension().appendingPathExtension("txt")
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
