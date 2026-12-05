import Foundation

/// Scans the save folder off the main actor for captured PNGs and their optional `.txt` OCR sidecars.
enum LibraryScanner {
    @concurrent
    static func scan(folder: URL) async -> [CaptureItem] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .creationDateKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: keys,
            options: .skipsHiddenFiles
        ) else {
            return []
        }

        // Index sidecar `.txt` files from the same directory listing to avoid probing missing sidecars.
        var sidecarsByName: [String: URL] = [:]
        var pngURLs: [URL] = []

        for file in files {
            let ext = file.pathExtension.lowercased()
            if ext == "png" {
                pngURLs.append(file)
            } else if ext == "txt" {
                sidecarsByName[file.lastPathComponent.lowercased()] = file
            }
        }

        var items: [CaptureItem] = []
        items.reserveCapacity(pngURLs.count)

        for url in pngURLs {
            if Task.isCancelled { return [] }
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile != false else { continue }

            let modificationDate = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
            let sidecarName = url.deletingPathExtension().appendingPathExtension("txt").lastPathComponent.lowercased()
            let sidecarURL = sidecarsByName[sidecarName]
            let ocrText: String = if let sidecarURL {
                (try? String(contentsOf: sidecarURL, encoding: .utf8)) ?? ""
            } else {
                ""
            }

            items.append(
                CaptureItem(
                    url: url,
                    fileName: url.lastPathComponent,
                    modificationDate: modificationDate,
                    ocrText: ocrText,
                    hasOCRSidecar: sidecarURL != nil
                )
            )
        }

        items.sort { lhs, rhs in
            if lhs.modificationDate != rhs.modificationDate {
                lhs.modificationDate > rhs.modificationDate
            } else {
                lhs.fileName > rhs.fileName
            }
        }

        return items
    }
}
