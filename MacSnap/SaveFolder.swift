import Foundation

enum SaveFolder {
    static let url = URL.picturesDirectory.appending(path: "MacSnap", directoryHint: .isDirectory)

    static var displayPath: String {
        (url.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath
    }

    static func ensureExists() {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            print("MacSnap: could not create save folder at \(url.path): \(error)")
        }
    }

    /// Returns the most recently modified PNG in the save folder, if any.
    static func latestCapture() -> URL? {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: url,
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
