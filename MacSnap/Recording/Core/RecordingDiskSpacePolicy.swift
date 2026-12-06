import Foundation

/// Pure thresholds and volume capacity queries for low-disk-space warnings and safe recording stop.
///
/// Uses decimal byte counts matching macOS Finder / `ByteCountFormatter.CountStyle.file` (`2 GB` warning
/// before/during recording, `500 MB` safe stop during recording) and reads
/// `URLResourceValues.volumeAvailableCapacityForImportantUsage` without creating folders on disk.
nonisolated enum RecordingDiskSpacePolicy {
    static let preStartWarningThresholdBytes: Int64 = 2_000_000_000
    static let recordingStopThresholdBytes: Int64 = 500_000_000
    static let recordingPollInterval: Duration = .seconds(5)

    static func evaluate(
        availableBytes: Int64?,
        warningThreshold: Int64 = preStartWarningThresholdBytes,
        criticalThreshold: Int64 = recordingStopThresholdBytes
    ) -> RecordingDiskSpaceStatus {
        guard let availableBytes else { return .sufficient }
        let clamped = max(0, availableBytes)
        if clamped < criticalThreshold {
            return .critical(availableBytes: clamped)
        }
        if clamped < warningThreshold {
            return .low(availableBytes: clamped)
        }
        return .sufficient
    }

    /// Walks up to the closest existing ancestor directory so querying volume capacity never
    /// creates the save folder prematurely.
    static func existingProbeURL(for url: URL, fileManager: FileManager = .default) -> URL {
        var candidate = url.standardizedFileURL
        while !fileManager.fileExists(atPath: candidate.path(percentEncoded: false)) {
            let parent = candidate.deletingLastPathComponent()
            if parent == candidate {
                break
            }
            candidate = parent
        }
        return candidate
    }

    /// Reads `volumeAvailableCapacityForImportantUsage` for the volume hosting `folderURL`.
    static func availableCapacityBytes(for folderURL: URL, fileManager: FileManager = .default) -> Int64? {
        let probeURL = existingProbeURL(for: folderURL, fileManager: fileManager)
        return try? probeURL
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }
}
