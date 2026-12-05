import Foundation
import ImageIO

/// Scans the save folder off the main actor for captured PNGs, image dimensions, and optional `.txt` OCR sidecars.
enum LibraryScanner {
    @concurrent
    static func scan(folder: URL, limit: Int? = nil) async -> [CaptureItem] {
        let keys: [URLResourceKey] = [
            .contentModificationDateKey,
            .creationDateKey,
            .isRegularFileKey,
            .fileSizeKey,
            .tagNamesKey,
        ]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: keys,
            options: .skipsHiddenFiles
        ) else {
            return []
        }

        // Index sidecar `.txt` files from the same directory listing to avoid probing missing sidecars.
        var sidecarsByName: [String: URL] = [:]
        var pngEntries: [(url: URL, fileName: String, modificationDate: Date, fileSize: Int64, tags: [String])] = []

        for file in files {
            if Task.isCancelled { return [] }
            let ext = file.pathExtension.lowercased()
            if ext == "png" {
                let values = try? file.resourceValues(forKeys: Set(keys))
                guard values?.isRegularFile != false else { continue }
                let modificationDate = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
                let fileSize = Int64(values?.fileSize ?? 0)
                let tags = values?.tagNames ?? []
                pngEntries.append(
                    (
                        url: file,
                        fileName: file.lastPathComponent,
                        modificationDate: modificationDate,
                        fileSize: fileSize,
                        tags: tags
                    )
                )
            } else if ext == "txt" {
                sidecarsByName[file.lastPathComponent.lowercased()] = file
            }
        }

        pngEntries.sort { lhs, rhs in
            if lhs.modificationDate != rhs.modificationDate {
                lhs.modificationDate > rhs.modificationDate
            } else {
                lhs.fileName > rhs.fileName
            }
        }

        let targetEntries: ArraySlice<(url: URL, fileName: String, modificationDate: Date, fileSize: Int64, tags: [String])> = if let limit {
            pngEntries.prefix(max(0, limit))
        } else {
            pngEntries[...]
        }

        var items: [CaptureItem] = []
        items.reserveCapacity(targetEntries.count)

        for entry in targetEntries {
            if Task.isCancelled { return [] }

            let sidecarName = entry.url.deletingPathExtension().appendingPathExtension("txt").lastPathComponent.lowercased()
            let sidecarURL = sidecarsByName[sidecarName]
            let ocrText: String = if let sidecarURL {
                (try? String(contentsOf: sidecarURL, encoding: .utf8)) ?? ""
            } else {
                ""
            }
            let metadata = imageMetadata(for: entry.url)

            items.append(
                CaptureItem(
                    url: entry.url,
                    fileName: entry.fileName,
                    modificationDate: entry.modificationDate,
                    fileSize: entry.fileSize,
                    pixelWidth: metadata.width,
                    pixelHeight: metadata.height,
                    ocrText: ocrText,
                    hasOCRSidecar: sidecarURL != nil,
                    windowName: metadata.windowName,
                    tags: entry.tags
                )
            )
        }

        return items
    }

    private nonisolated static func imageMetadata(for url: URL) -> (width: Int?, height: Int?, windowName: String?) {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return (nil, nil, nil)
        }

        let width = properties[kCGImagePropertyPixelWidth] as? Int
        let height = properties[kCGImagePropertyPixelHeight] as? Int
        let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any]
        let rawTitle = (png?[kCGImagePropertyPNGTitle] as? String)
            ?? (png?[kCGImagePropertyPNGDescription] as? String)
        let cleaned = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let windowName: String? = if let cleaned, !cleaned.isEmpty, cleaned != url.lastPathComponent {
            cleaned
        } else {
            nil
        }
        return (width, height, windowName)
    }
}
