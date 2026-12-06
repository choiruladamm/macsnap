import Foundation
import OSLog
import Synchronization

/// Tracks active export temp files and deletes stale hidden export artifacts
/// (`.macsnap-export-*.mp4`, `.macsnap-gif-*.gif`) left behind if the app quit mid-export.
nonisolated enum RecordingExportTempCleanup {
    /// Minimum age (5 minutes) before a leftover hidden export temp file is considered stale.
    static let defaultMinimumAge: TimeInterval = 5 * 60

    private static let logger = Logger(subsystem: "com.choiruladamm.macsnap", category: "recording")
    private static let activeTempPaths = Mutex<Set<String>>([])

    /// Marks `url` as currently in use by an active export so concurrent cleanup skips it.
    static func registerActiveTempFile(_ url: URL) {
        let key = standardizedPath(url)
        activeTempPaths.withLock { _ = $0.insert(key) }
    }

    /// Unmarks `url` once the export finishes, fails, or cancels.
    static func unregisterActiveTempFile(_ url: URL) {
        let key = standardizedPath(url)
        activeTempPaths.withLock { _ = $0.remove(key) }
    }

    /// Returns `true` when `fileName` matches a hidden MacSnap MP4 or GIF export temp file.
    static func isExportTempFileName(_ fileName: String) -> Bool {
        let isMP4Temp = fileName.hasPrefix(RecordingFileNaming.mp4ExportTempPrefix)
            && fileName.hasSuffix(".\(RecordingFileNaming.videoFileExtension)")
        let isGIFTemp = fileName.hasPrefix(RecordingFileNaming.gifExportTempPrefix)
            && fileName.hasSuffix(".\(RecordingFileNaming.gifFileExtension)")
        return isMP4Temp || isGIFTemp
    }

    /// Deletes stale hidden export temp files in `folderURL` that are older than `minimumAge`
    /// and not currently registered as in use.
    @discardableResult
    static func removeStaleFiles(
        in folderURL: URL,
        olderThan minimumAge: TimeInterval = defaultMinimumAge,
        now: Date = .now,
        excluding excludedURLs: Set<URL> = []
    ) -> [URL] {
        let fm = FileManager.default
        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .contentModificationDateKey,
            .creationDateKey,
        ]
        guard let contents = try? fm.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: Array(resourceKeys),
            options: []
        ) else {
            return []
        }

        var protectedPaths = activeTempPaths.withLock { $0 }
        for url in excludedURLs {
            protectedPaths.insert(standardizedPath(url))
        }

        let safeMinimumAge = max(0, minimumAge)
        var removed: [URL] = []

        for url in contents {
            guard isExportTempFileName(url.lastPathComponent) else { continue }
            guard !protectedPaths.contains(standardizedPath(url)) else { continue }

            guard let values = try? url.resourceValues(forKeys: resourceKeys),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  let modifiedAt = values.contentModificationDate ?? values.creationDate else {
                continue
            }

            guard now.timeIntervalSince(modifiedAt) >= safeMinimumAge else {
                continue
            }

            do {
                try fm.removeItem(at: url)
                removed.append(url)
            } catch {
                logger.debug("Could not remove stale export temp file \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        if !removed.isEmpty {
            logger.info("Removed \(removed.count, privacy: .public) stale export temp file(s)")
        }
        return removed
    }

    private static func standardizedPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
    }
}
