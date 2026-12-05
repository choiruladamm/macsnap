import AVFoundation
import Foundation
import ImageIO

/// Scans the save folder off the main actor for captured PNG screenshots and MP4/MOV recordings,
/// along with dimensions, video duration, and optional `.txt` / `.events.json` sidecars.
enum LibraryScanner {
    @concurrent
    static func scan(folder: URL, limit: Int? = nil, excluding excludedURLs: Set<URL> = []) async -> [CaptureItem] {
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

        let normalizedExcludedURLs = Set(
            excludedURLs.map { $0.resolvingSymlinksInPath().standardizedFileURL }
        )

        // Index sidecars from the same directory listing to avoid probing missing files.
        var ocrSidecarsByName: [String: URL] = [:]
        var eventLogSidecarsByName: Set<String> = []
        var captureEntries: [(url: URL, fileName: String, isVideo: Bool, modificationDate: Date, fileSize: Int64, tags: [String])] = []

        for file in files {
            if Task.isCancelled { return [] }
            if !normalizedExcludedURLs.isEmpty,
               normalizedExcludedURLs.contains(file.resolvingSymlinksInPath().standardizedFileURL) {
                continue
            }
            let lowerName = file.lastPathComponent.lowercased()
            let ext = file.pathExtension.lowercased()
            if ext == "png" || RecordingFileNaming.supportedVideoExtensions.contains(ext) {
                let values = try? file.resourceValues(forKeys: Set(keys))
                guard values?.isRegularFile != false else { continue }
                let modificationDate = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
                let fileSize = Int64(values?.fileSize ?? 0)
                let tags = values?.tagNames ?? []
                captureEntries.append(
                    (
                        url: file,
                        fileName: file.lastPathComponent,
                        isVideo: ext != "png",
                        modificationDate: modificationDate,
                        fileSize: fileSize,
                        tags: tags
                    )
                )
            } else if ext == "txt" {
                ocrSidecarsByName[lowerName] = file
            } else if lowerName.hasSuffix(RecordingFileNaming.eventsSidecarSuffix) {
                eventLogSidecarsByName.insert(lowerName)
            }
        }

        captureEntries.sort { lhs, rhs in
            if lhs.modificationDate != rhs.modificationDate {
                lhs.modificationDate > rhs.modificationDate
            } else {
                lhs.fileName > rhs.fileName
            }
        }

        let targetEntries = if let limit {
            captureEntries.prefix(max(0, limit))
        } else {
            captureEntries[...]
        }

        var items: [CaptureItem] = []
        items.reserveCapacity(targetEntries.count)

        for entry in targetEntries {
            if Task.isCancelled { return [] }

            if entry.isVideo {
                let eventLogName = RecordingFileNaming.eventsSidecarURL(for: entry.url).lastPathComponent.lowercased()
                let hasEventLog = eventLogSidecarsByName.contains(eventLogName)
                let videoMeta = await videoMetadata(for: entry.url)

                items.append(
                    CaptureItem(
                        url: entry.url,
                        fileName: entry.fileName,
                        modificationDate: entry.modificationDate,
                        fileSize: entry.fileSize,
                        pixelWidth: videoMeta.width,
                        pixelHeight: videoMeta.height,
                        isVideo: true,
                        duration: videoMeta.duration,
                        hasEventLog: hasEventLog,
                        ocrText: "",
                        hasOCRSidecar: false,
                        windowName: nil,
                        tags: entry.tags
                    )
                )
            } else {
                let sidecarName = entry.url.deletingPathExtension().appendingPathExtension("txt").lastPathComponent.lowercased()
                let sidecarURL = ocrSidecarsByName[sidecarName]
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
                        isVideo: false,
                        duration: nil,
                        hasEventLog: false,
                        ocrText: ocrText,
                        hasOCRSidecar: sidecarURL != nil,
                        windowName: metadata.windowName,
                        tags: entry.tags
                    )
                )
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

    private nonisolated static func videoMetadata(for url: URL) async -> (width: Int?, height: Int?, duration: TimeInterval?) {
        let asset = AVURLAsset(url: url)
        var durationSeconds: TimeInterval?
        if let duration = try? await asset.load(.duration),
           duration.isValid,
           !duration.isIndefinite,
           duration.seconds.isFinite,
           duration.seconds >= 0 {
            durationSeconds = duration.seconds
        }

        var width: Int?
        var height: Int?
        if let tracks = try? await asset.loadTracks(withMediaType: .video),
           let track = tracks.first,
           let (naturalSize, transform) = try? await track.load(.naturalSize, .preferredTransform) {
            let transformed = naturalSize.applying(transform)
            let w = Int(abs(transformed.width).rounded())
            let h = Int(abs(transformed.height).rounded())
            if w > 0, h > 0 {
                width = w
                height = h
            }
        }

        return (width, height, durationSeconds)
    }
}
