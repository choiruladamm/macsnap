import AppKit
import Foundation
import UniformTypeIdentifiers

/// Extracts standardized local file URLs from dropped `NSItemProvider`s or pasteboards.
enum ShelfDropDecoder {
    /// Decodes all file URLs from `providers` in their original order, ignoring non-file items.
    static func extractFileURLs(from providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        urls.reserveCapacity(providers.count)
        for provider in providers {
            if let url = await loadFileURL(from: provider) {
                urls.append(url)
            }
        }
        return urls
    }

    /// Decodes file URLs directly from an AppKit dragging pasteboard.
    static func extractFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
        ]
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else {
            return []
        }
        return urls.filter(\.isFileURL).map(\.standardizedFileURL)
    }

    /// Loads a single local file URL from `provider`, supporting `Data`, `URL`, `NSURL`, and `String` encodings.
    static func loadFileURL(from provider: NSItemProvider) async -> URL? {
        guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else {
            return nil
        }

        return await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let decoded = decodeFileURL(from: item)
                continuation.resume(returning: decoded)
            }
        }
    }

    private nonisolated static func decodeFileURL(from item: (any NSSecureCoding)?) -> URL? {
        let rawURL: URL? = switch item {
        case let data as Data:
            URL(dataRepresentation: data, relativeTo: nil)
        case let url as URL:
            url
        case let nsURL as NSURL:
            nsURL as URL
        case let string as String:
            if let parsed = URL(string: string), parsed.isFileURL {
                parsed
            } else if string.hasPrefix("/") {
                URL(filePath: string)
            } else {
                nil
            }
        default:
            nil
        }

        guard let rawURL, rawURL.isFileURL else { return nil }
        return rawURL.standardizedFileURL
    }
}
