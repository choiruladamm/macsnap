import AVFoundation
import CoreMedia
import Foundation

/// Off-main-actor, cancellable exporter that renders a master recording + `.events.json` into
/// `<name> (zoomed).mp4` using `RecordingVideoCompositor` while passing audio through untouched.
///
/// Non-destructive guarantee: the master `.mp4` and `.events.json` are opened read-only and never modified.
nonisolated enum RecordingExporter {
    nonisolated enum EventLogLoadResult: Sendable {
        case loaded(RecordingEventLog)
        case missing
    }

    /// Injectable file-move seam for atomic export finalization and failure-cleanup tests.
    nonisolated struct FileMover: Sendable {
        let moveItem: @Sendable (URL, URL) throws -> Void

        static let live = FileMover { src, dst in
            try FileManager.default.moveItem(at: src, to: dst)
        }
    }

    static let missingEventLogWarning = "Cursor and zoom data wasn’t found — exported without cursor or auto-zoom."
    static let unreadableEventLogFallbackWarning = "Exported without cursor or auto-zoom because cursor and zoom data couldn’t be read."

    /// Reads and decodes a sidecar `.events.json` file off the main actor.
    ///
    /// Returns `.missing` when the file does not exist; throws `RecordingExportError` when the file
    /// exists but cannot be read, cannot be decoded, or uses an unsupported schema version.
    static func loadEventLog(at url: URL) throws -> EventLogLoadResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path(percentEncoded: false)) else {
            return .missing
        }
        do {
            let data = try Data(contentsOf: url)
            let log = try RecordingEventLog.decodeJSON(data)
            return .loaded(log)
        } catch let error as RecordingEventLogError {
            switch error {
            case let .unsupportedSchemaVersion(found, maxSupported):
                throw RecordingExportError.eventLogUnsupportedSchemaVersion(
                    found: found,
                    maxSupported: maxSupported
                )
            }
        } catch {
            throw RecordingExportError.eventLogUnreadable(url, reason: error.localizedDescription)
        }
    }

    /// Exports `masterVideoURL` with auto-zoom and cursor redraw.
    ///
    /// - Parameters:
    ///   - masterVideoURL: The F8a raw master recording (read-only).
    ///   - eventLogURL: Optional path to `<name>.events.json` (defaults to `RecordingFileNaming.eventsSidecarURL(for:)`).
    ///   - overrideSegments: Optional pre-edited segments (used by F8c editor); when `nil`, `ZoomPlanner` runs automatically.
    ///   - trimRange: Optional non-destructive start/end trim range on the master timeline.
    ///   - outputURL: Optional explicit output URL; when `nil`, creates a collision-free `<name> (zoomed).mp4` next to the master.
    ///   - config: Codec, resolution, planner, cursor, and frame style configuration.
    ///   - allowExportWithoutEventLog: When `false` (default), an unreadable or unsupported `.events.json`
    ///     throws instead of silently exporting without cursor and zoom. Set to `true` only after explicit user confirmation.
    ///   - fileMover: File move operation used to commit the temporary export file to its final destination.
    ///   - onProgress: Progress callback receiving values in `0.0...1.0`.
    @concurrent
    static func export(
        masterVideoURL: URL,
        eventLogURL: URL? = nil,
        overrideSegments: [ZoomSegment]? = nil,
        trimRange: RecordingTrimRange? = nil,
        outputURL: URL? = nil,
        config: RecordingExportConfig = .default,
        allowExportWithoutEventLog: Bool = false,
        fileMover: FileMover = .live,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> RecordingExportResult {
        try Task.checkCancellation()

        let fm = FileManager.default
        guard fm.fileExists(atPath: masterVideoURL.path(percentEncoded: false)) else {
            throw RecordingExportError.masterFileMissing(masterVideoURL)
        }

        let resolvedEventLogURL = eventLogURL ?? RecordingFileNaming.eventsSidecarURL(for: masterVideoURL)
        let eventLog: RecordingEventLog?
        let exportWarning: String?
        do {
            switch try loadEventLog(at: resolvedEventLogURL) {
            case let .loaded(log):
                eventLog = log
                exportWarning = nil
            case .missing:
                eventLog = nil
                exportWarning = missingEventLogWarning
            }
        } catch let error as RecordingExportError where allowExportWithoutEventLog && error.isEventLogError {
            eventLog = nil
            exportWarning = unreadableEventLogFallbackWarning
        }

        let asset = AVURLAsset(url: masterVideoURL)
        let videoInfo = try await RecordingVideoCompositionBuilder.loadVideoInfo(for: asset)
        try Task.checkCancellation()

        let renderPlan = RecordingRenderPlan.make(
            eventLog: eventLog,
            overrideSegments: overrideSegments,
            sourceSize: videoInfo.naturalSize,
            duration: videoInfo.duration.seconds,
            frameRate: videoInfo.frameRate,
            config: config
        )

        let videoComposition = RecordingVideoCompositionBuilder.makeVideoComposition(
            videoTrackID: videoInfo.track.trackID,
            duration: videoInfo.duration,
            renderPlan: renderPlan
        )

        let destinationFolder = (outputURL ?? masterVideoURL).deletingLastPathComponent()
        let tempURL = destinationFolder.appending(
            path: "\(RecordingFileNaming.mp4ExportTempPrefix)\(UUID().uuidString).\(RecordingFileNaming.videoFileExtension)"
        )
        try? fm.removeItem(at: tempURL)
        RecordingExportTempCleanup.registerActiveTempFile(tempURL)
        defer { RecordingExportTempCleanup.unregisterActiveTempFile(tempURL) }

        let presetName = exportPreset(for: config.codec)
        guard let exportSession = AVAssetExportSession(asset: asset, presetName: presetName) else {
            throw RecordingExportError.exportSessionCreationFailed(presetName)
        }

        exportSession.videoComposition = videoComposition
        exportSession.shouldOptimizeForNetworkUse = true

        let resolvedTrim = trimRange?.clamped(to: videoInfo.duration.seconds)
        if let resolvedTrim, resolvedTrim.isTrimmed(totalDuration: videoInfo.duration.seconds) {
            let start = CMTime(seconds: resolvedTrim.startTime, preferredTimescale: 600)
            let duration = CMTime(seconds: resolvedTrim.duration, preferredTimescale: 600)
            exportSession.timeRange = CMTimeRange(start: start, duration: duration)
        }
        let exportedDuration = resolvedTrim?.duration ?? renderPlan.duration

        onProgress?(0.0)

        let states = exportSession.states(updateInterval: 0.1)
        let progressTask = Task { @concurrent in
            for await state in states {
                if Task.isCancelled { break }
                if case let .exporting(progress) = state {
                    onProgress?(min(max(progress.fractionCompleted, 0.0), 0.99))
                }
            }
        }

        do {
            try await exportSession.export(to: tempURL, as: .mp4)
            progressTask.cancel()
        } catch is CancellationError {
            progressTask.cancel()
            try? fm.removeItem(at: tempURL)
            throw RecordingExportError.cancelled
        } catch {
            progressTask.cancel()
            try? fm.removeItem(at: tempURL)
            if Task.isCancelled {
                throw RecordingExportError.cancelled
            }
            throw RecordingExportError.exportFailed(error.localizedDescription)
        }

        if Task.isCancelled {
            try? fm.removeItem(at: tempURL)
            throw RecordingExportError.cancelled
        }

        let finalURL = try finalizeExportFile(
            tempURL: tempURL,
            explicitOutputURL: outputURL,
            moveItem: fileMover.moveItem,
            nextCandidateURL: { isTaken in
                RecordingFileNaming.zoomedExportURL(for: masterVideoURL, fileExists: isTaken)
            }
        )

        onProgress?(1.0)

        return RecordingExportResult(
            outputURL: finalURL,
            outputSize: renderPlan.outputSize,
            duration: exportedDuration,
            segmentCount: renderPlan.segments.count,
            warning: exportWarning
        )
    }

    static func finalizeExportFile(
        tempURL: URL,
        explicitOutputURL: URL?,
        moveItem: @Sendable (URL, URL) throws -> Void,
        nextCandidateURL: ((URL) -> Bool) -> URL
    ) throws -> URL {
        let fm = FileManager.default
        RecordingFileNaming.applyStandardFilePermissions(to: tempURL)

        if let explicitOutputURL {
            var isDirectory: ObjCBool = false
            let path = explicitOutputURL.path(percentEncoded: false)
            let replacesExistingFile = fm.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
            do {
                if replacesExistingFile {
                    // Atomic swap: the existing file survives if the replace fails.
                    _ = try fm.replaceItemAt(explicitOutputURL, withItemAt: tempURL)
                } else {
                    try moveItem(tempURL, explicitOutputURL)
                }
                return explicitOutputURL
            } catch {
                try? fm.removeItem(at: tempURL)
                throw RecordingExportError.exportFailed(error.localizedDescription)
            }
        }

        let maxAttempts = 5
        var attemptedPaths: Set<String> = []
        var lastError: Error?

        for _ in 0..<maxAttempts {
            let candidate = nextCandidateURL { url in
                let path = url.path(percentEncoded: false)
                return attemptedPaths.contains(path) || fm.fileExists(atPath: path)
            }
            attemptedPaths.insert(candidate.path(percentEncoded: false))

            do {
                try moveItem(tempURL, candidate)
                return candidate
            } catch {
                lastError = error
                guard fm.fileExists(atPath: tempURL.path(percentEncoded: false)) else {
                    break
                }
            }
        }

        try? fm.removeItem(at: tempURL)
        throw RecordingExportError.exportFailed(
            lastError?.localizedDescription ?? "Could not save exported file."
        )
    }

    private static func exportPreset(for codec: RecordingExportCodec) -> String {
        switch codec {
        case .h264: AVAssetExportPresetHighestQuality
        case .hevc: AVAssetExportPresetHEVCHighestQuality
        }
    }
}
