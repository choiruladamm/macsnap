import AVFoundation
import CoreMedia
import Foundation

/// Off-main-actor, cancellable exporter that renders a master recording + `.events.json` into
/// `<name> (zoomed).mp4` using `RecordingVideoCompositor` while passing audio through untouched.
///
/// Non-destructive guarantee: the master `.mp4` and `.events.json` are opened read-only and never modified.
nonisolated enum RecordingExporter {
    /// Exports `masterVideoURL` with auto-zoom and cursor redraw.
    ///
    /// - Parameters:
    ///   - masterVideoURL: The F8a raw master recording (read-only).
    ///   - eventLogURL: Optional path to `<name>.events.json` (defaults to `RecordingFileNaming.eventsSidecarURL(for:)`).
    ///   - overrideSegments: Optional pre-edited segments (used by F8c editor); when `nil`, `ZoomPlanner` runs automatically.
    ///   - trimRange: Optional non-destructive start/end trim range on the master timeline.
    ///   - outputURL: Optional explicit output URL; when `nil`, creates a collision-free `<name> (zoomed).mp4` next to the master.
    ///   - config: Codec, resolution, planner, cursor, and frame style configuration.
    ///   - onProgress: Progress callback receiving values in `0.0...1.0`.
    @concurrent
    static func export(
        masterVideoURL: URL,
        eventLogURL: URL? = nil,
        overrideSegments: [ZoomSegment]? = nil,
        trimRange: RecordingTrimRange? = nil,
        outputURL: URL? = nil,
        config: RecordingExportConfig = .default,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> RecordingExportResult {
        try Task.checkCancellation()

        let fm = FileManager.default
        guard fm.fileExists(atPath: masterVideoURL.path(percentEncoded: false)) else {
            throw RecordingExportError.masterFileMissing(masterVideoURL)
        }

        let resolvedEventLogURL = eventLogURL ?? RecordingFileNaming.eventsSidecarURL(for: masterVideoURL)
        let eventLog: RecordingEventLog?
        if fm.fileExists(atPath: resolvedEventLogURL.path(percentEncoded: false)),
           let data = try? Data(contentsOf: resolvedEventLogURL) {
            eventLog = try? RecordingEventLog.decodeJSON(data)
        } else {
            eventLog = nil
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

        let destinationURL = outputURL ?? RecordingFileNaming.zoomedExportURL(for: masterVideoURL)
        let tempURL = destinationURL
            .deletingLastPathComponent()
            .appending(path: ".macsnap-export-\(UUID().uuidString).mp4")
        try? fm.removeItem(at: tempURL)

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

        let finalURL = outputURL ?? RecordingFileNaming.zoomedExportURL(for: masterVideoURL)
        if outputURL != nil {
            try? fm.removeItem(at: finalURL)
        }
        try fm.moveItem(at: tempURL, to: finalURL)

        onProgress?(1.0)

        return RecordingExportResult(
            outputURL: finalURL,
            outputSize: renderPlan.outputSize,
            duration: exportedDuration,
            segmentCount: renderPlan.segments.count
        )
    }

    private static func exportPreset(for codec: RecordingExportCodec) -> String {
        switch codec {
        case .h264: AVAssetExportPresetHighestQuality
        case .hevc: AVAssetExportPresetHEVCHighestQuality
        }
    }
}
