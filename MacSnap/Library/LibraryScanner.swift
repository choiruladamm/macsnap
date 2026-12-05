import Foundation
import ImageIO

/// Scans the save folder off the main actor for captured PNGs, image dimensions, and optional `.txt` OCR sidecars.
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
            let metadata = imageMetadata(for: url)

            items.append(
                CaptureItem(
                    url: url,
                    fileName: url.lastPathComponent,
                    modificationDate: modificationDate,
                    pixelWidth: metadata.width,
                    pixelHeight: metadata.height,
                    ocrText: ocrText,
                    hasOCRSidecar: sidecarURL != nil,
                    windowName: metadata.windowName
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
