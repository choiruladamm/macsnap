import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import VideoToolbox

/// Off-main-actor, cancellable exporter that renders a master recording + `.events.json` into
/// `<name> (zoomed).mp4` using `RecordingVideoCompositor` via `AVAssetReader` + `AVAssetWriter`
/// while preserving target frame rate at full Retina source resolutions and passing audio through.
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

    /// Compositor for MP4 export: renders straight into encoder-native 4:2:0, so the H.264/HEVC
    /// encoder takes frames without a BGRA→YUV conversion (#106).
    static let videoCompositor: RecordingVideoCompositor.Type = RecordingVideoCompositorYUV.self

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

    /// #129: an export that plans zoom itself (no editor segments) reads click outcomes first, so it
    /// matches what the editor shows for an unedited recording. Cancelled with the export.
    static func autoPlanOutcomes(
        masterVideoURL: URL,
        eventLog: RecordingEventLog?,
        overrideSegments: [ZoomSegment]?,
        config: RecordingExportConfig
    ) async throws -> [ZoomActionOutcome] {
        guard overrideSegments == nil, config.autoZoomEnabled, let eventLog else { return [] }
        let outcomes = await ZoomActionOutcome.analyze(videoURL: masterVideoURL, log: eventLog)
        try Task.checkCancellation()
        return outcomes ?? []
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
    ///   - compositor: Compositor class; tests pass a legacy BGRA compositor to compare output colors.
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
        compositor: RecordingVideoCompositor.Type = videoCompositor,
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
        let outcomes = try await autoPlanOutcomes(masterVideoURL: masterVideoURL, eventLog: eventLog, overrideSegments: overrideSegments, config: config)

        let renderPlan = RecordingRenderPlan.make(
            eventLog: eventLog,
            overrideSegments: overrideSegments,
            sourceSize: videoInfo.naturalSize,
            duration: videoInfo.duration.seconds,
            frameRate: videoInfo.frameRate,
            config: config,
            outcomes: outcomes
        )

        let videoComposition = RecordingVideoCompositionBuilder.makeVideoComposition(
            videoTrackID: videoInfo.track.trackID,
            duration: videoInfo.duration,
            renderPlan: renderPlan,
            compositor: compositor
        )

        let destinationFolder = (outputURL ?? masterVideoURL).deletingLastPathComponent()
        let tempURL = destinationFolder.appending(
            path: "\(RecordingFileNaming.mp4ExportTempPrefix)\(UUID().uuidString).\(RecordingFileNaming.videoFileExtension)"
        )
        try? fm.removeItem(at: tempURL)
        RecordingExportTempCleanup.registerActiveTempFile(tempURL)
        defer { RecordingExportTempCleanup.unregisterActiveTempFile(tempURL) }

        let resolvedTrim = trimRange?.clamped(to: videoInfo.duration.seconds)
        let isTrimmed = resolvedTrim?.isTrimmed(totalDuration: videoInfo.duration.seconds) ?? false
        let exportedDuration = resolvedTrim?.duration ?? renderPlan.duration

        let sessionStartTime: CMTime
        let sessionEndTime: CMTime?
        if isTrimmed, let resolvedTrim {
            let start = CMTime(seconds: resolvedTrim.startTime, preferredTimescale: 600)
            let duration = CMTime(seconds: resolvedTrim.duration, preferredTimescale: 600)
            sessionStartTime = start
            sessionEndTime = CMTimeAdd(start, duration)
        } else {
            sessionStartTime = .zero
            sessionEndTime = nil
        }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw RecordingExportError.exportFailed(error.localizedDescription)
        }
        if isTrimmed, let sessionEndTime {
            reader.timeRange = CMTimeRange(start: sessionStartTime, end: sessionEndTime)
        }

        let writerStagingDir = fm.temporaryDirectory.appending(
            path: "macsnap-writer-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let hasWriterStagingDir = (try? fm.createDirectory(at: writerStagingDir, withIntermediateDirectories: true)) != nil
        defer { try? fm.removeItem(at: writerStagingDir) }

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: tempURL, fileType: .mp4)
        } catch {
            throw RecordingExportError.exportSessionCreationFailed(config.codec.title)
        }
        writer.shouldOptimizeForNetworkUse = true
        if hasWriterStagingDir { writer.directoryForTemporaryFiles = writerStagingDir }

        let videoReaderOutput = AVAssetReaderVideoCompositionOutput(
            videoTracks: [videoInfo.track],
            videoSettings: RecordingVideoCompositor.pixelBufferAttributes(compositor.outputPixelFormat)
        )
        videoReaderOutput.videoComposition = videoComposition
        videoReaderOutput.alwaysCopiesSampleData = false

        let videoSettings = videoOutputSettings(
            codec: config.codec,
            size: renderPlan.outputSize,
            frameRate: renderPlan.frameRate
        )
        let videoWriterInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoWriterInput.expectsMediaDataInRealTime = false

        guard reader.canAdd(videoReaderOutput), writer.canAdd(videoWriterInput) else {
            throw RecordingExportError.exportSessionCreationFailed(config.codec.title)
        }
        reader.add(videoReaderOutput)
        writer.add(videoWriterInput)

        var trackPumps: [ExportPipelinePump.TrackPump] = [
            .init(readerOutput: videoReaderOutput, writerInput: videoWriterInput, isVideo: true),
        ]

        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        try Task.checkCancellation()
        for audioTrack in audioTracks {
            if let audioPump = try await makeAudioTrackPump(
                for: audioTrack,
                reader: reader,
                writer: writer
            ) {
                trackPumps.append(audioPump)
            }
        }

        onProgress?(0.0)

        let pump = ExportPipelinePump(
            reader: reader,
            writer: writer,
            tracks: trackPumps,
            sessionStartTime: sessionStartTime,
            sessionEndTime: sessionEndTime,
            expectedDuration: exportedDuration,
            onProgress: onProgress
        )

        do {
            try await withTaskCancellationHandler {
                try await pump.run()
            } onCancel: {
                pump.cancel()
            }
        } catch RecordingExportError.cancelled {
            cleanupTempArtifacts(at: tempURL)
            throw RecordingExportError.cancelled
        } catch is CancellationError {
            cleanupTempArtifacts(at: tempURL)
            throw RecordingExportError.cancelled
        } catch let error as RecordingExportError {
            cleanupTempArtifacts(at: tempURL)
            throw error
        } catch {
            cleanupTempArtifacts(at: tempURL)
            if Task.isCancelled {
                throw RecordingExportError.cancelled
            }
            throw RecordingExportError.exportFailed(error.localizedDescription)
        }

        if Task.isCancelled {
            cleanupTempArtifacts(at: tempURL)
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

    /// Removes the temporary export file and any AVFoundation `.sb-*` safe-save sidecar left behind on cancel/failure.
    private static func cleanupTempArtifacts(at tempURL: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: tempURL)
        let directory = tempURL.deletingLastPathComponent()
        let sidecarPrefix = "\(tempURL.lastPathComponent).sb-"
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return
        }
        for entry in entries where entry.lastPathComponent.hasPrefix(sidecarPrefix) {
            try? fm.removeItem(at: entry)
        }
    }

    /// Explicit `AVAssetWriterInput` video settings using AutoLevel profiles and expected source frame rate
    /// so Retina source-resolution exports keep full 60 fps instead of being capped to 30 fps by H.264 Level 5.1.
    static func videoOutputSettings(
        codec: RecordingExportCodec,
        size: CGSize,
        frameRate: Double
    ) -> [String: Any] {
        let width = max(2, Int(size.width.rounded()) & ~1)
        let height = max(2, Int(size.height.rounded()) & ~1)
        let fps = max(1, min(120, Int(frameRate.rounded())))

        let codecType: AVVideoCodecType
        let profileLevel: String

        switch codec {
        case .h264:
            codecType = .h264
            profileLevel = AVVideoProfileLevelH264HighAutoLevel
        case .hevc:
            codecType = .hevc
            profileLevel = kVTProfileLevel_HEVC_Main_AutoLevel as String
        }

        let averageBitRate = RecordingExportSizeEstimator.targetVideoBitRate(
            codec: codec,
            size: size,
            frameRate: frameRate
        )

        let compressionProperties: [String: Any] = [
            AVVideoAverageBitRateKey: averageBitRate,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps * 2,
            AVVideoMaxKeyFrameIntervalDurationKey: 2.0,
            AVVideoProfileLevelKey: profileLevel,
        ]

        return [
            AVVideoCodecKey: codecType,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compressionProperties,
            // Screen content is sRGB/Rec.709; tag it even when the source master isn't.
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ]
    }

    private static func makeAudioTrackPump(
        for audioTrack: AVAssetTrack,
        reader: AVAssetReader,
        writer: AVAssetWriter
    ) async throws -> ExportPipelinePump.TrackPump? {
        let formatDescriptions = try await audioTrack.load(.formatDescriptions)
        let sourceFormatHint = formatDescriptions.first
        let subType = sourceFormatHint.map { CMFormatDescriptionGetMediaSubType($0) }

        if subType == kAudioFormatMPEG4AAC {
            let passthroughOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            passthroughOutput.alwaysCopiesSampleData = false
            let passthroughInput = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: nil,
                sourceFormatHint: sourceFormatHint
            )
            passthroughInput.expectsMediaDataInRealTime = false
            if reader.canAdd(passthroughOutput), writer.canAdd(passthroughInput) {
                reader.add(passthroughOutput)
                writer.add(passthroughInput)
                return .init(readerOutput: passthroughOutput, writerInput: passthroughInput, isVideo: false)
            }
        }

        let asbd = sourceFormatHint.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
        let sampleRate = (asbd?.mSampleRate ?? 48_000) > 0 ? (asbd?.mSampleRate ?? 48_000) : 48_000
        let channelCount = max(1, min(2, Int(asbd?.mChannelsPerFrame ?? 2)))

        let pcmReaderSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let aacWriterSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channelCount,
            AVEncoderBitRateKey: channelCount == 1 ? 96_000 : 192_000,
        ]

        let decodedOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: pcmReaderSettings)
        decodedOutput.alwaysCopiesSampleData = false
        let encodedInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacWriterSettings)
        encodedInput.expectsMediaDataInRealTime = false

        guard reader.canAdd(decodedOutput), writer.canAdd(encodedInput) else {
            return nil
        }
        reader.add(decodedOutput)
        writer.add(encodedInput)
        return .init(readerOutput: decodedOutput, writerInput: encodedInput, isVideo: false)
    }

    /// Drives `AVAssetReader` outputs into `AVAssetWriter` inputs on a single serial dispatch queue.
    ///
    /// Safety invariant for `@unchecked Sendable`:
    /// - `cancelRequested` is protected by `Synchronization.Mutex`.
    /// - All mutable state (`reader`, `writer`, `tracks`, `remainingTracks`, `videoFramesWritten`,
    ///   `isFinishingWriter`, `didTerminate`, `continuation`, `lastReportedProgress`) is accessed
    ///   exclusively on the serial `pumpQueue` once `run()` starts.
    private nonisolated final class ExportPipelinePump: @unchecked Sendable {
        struct TrackPump {
            let readerOutput: AVAssetReaderOutput
            let writerInput: AVAssetWriterInput
            let isVideo: Bool
            var isFinished = false
        }

        private enum SampleStepOutcome {
            case appended
            case eof
            case failed(String)
        }

        private let pumpQueue = DispatchQueue(
            label: "com.choiruladamm.macsnap.recording.export-pump",
            qos: .userInitiated
        )
        private let cancelRequested = Mutex<Bool>(false)

        private let reader: AVAssetReader
        private let writer: AVAssetWriter
        private var tracks: [TrackPump]
        private var remainingTracks: Int
        private let sessionStartTime: CMTime
        private let sessionEndTime: CMTime?
        private let expectedDuration: Double
        private let onProgress: (@Sendable (Double) -> Void)?

        private var videoFramesWritten = 0
        private var lastReportedProgress = 0.0
        private var isFinishingWriter = false
        private var didTerminate = false
        private var continuation: CheckedContinuation<Void, Error>?

        init(
            reader: AVAssetReader,
            writer: AVAssetWriter,
            tracks: [TrackPump],
            sessionStartTime: CMTime,
            sessionEndTime: CMTime?,
            expectedDuration: Double,
            onProgress: (@Sendable (Double) -> Void)?
        ) {
            self.reader = reader
            self.writer = writer
            self.tracks = tracks
            self.remainingTracks = tracks.count
            self.sessionStartTime = sessionStartTime
            self.sessionEndTime = sessionEndTime
            self.expectedDuration = expectedDuration
            self.onProgress = onProgress
        }

        func run() async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                pumpQueue.async {
                    self.startOnQueue(continuation: continuation)
                }
            }
        }

        func cancel() {
            cancelRequested.withLock { $0 = true }
            pumpQueue.async {
                self.terminateOnQueue(with: .failure(RecordingExportError.cancelled))
            }
        }

        private func startOnQueue(continuation: CheckedContinuation<Void, Error>) {
            guard !didTerminate, !cancelRequested.withLock({ $0 }) else {
                didTerminate = true
                continuation.resume(throwing: RecordingExportError.cancelled)
                return
            }

            self.continuation = continuation

            guard reader.startReading() else {
                let message = reader.error?.localizedDescription ?? "Could not start reading recording frames."
                terminateOnQueue(with: .failure(RecordingExportError.exportFailed(message)))
                return
            }

            guard writer.startWriting() else {
                let message = writer.error?.localizedDescription ?? "Could not start writing exported video."
                terminateOnQueue(with: .failure(RecordingExportError.exportFailed(message)))
                return
            }

            writer.startSession(atSourceTime: sessionStartTime)

            for index in tracks.indices {
                let input = tracks[index].writerInput
                input.requestMediaDataWhenReady(on: pumpQueue) { [weak self] in
                    self?.drainTrackOnQueue(at: index)
                }
            }
        }

        private func drainTrackOnQueue(at index: Int) {
            guard !didTerminate, !isFinishingWriter else { return }
            if cancelRequested.withLock({ $0 }) {
                terminateOnQueue(with: .failure(RecordingExportError.cancelled))
                return
            }
            guard !tracks[index].isFinished else { return }

            let input = tracks[index].writerInput
            let output = tracks[index].readerOutput
            let isVideo = tracks[index].isVideo

            while input.isReadyForMoreMediaData {
                if didTerminate || isFinishingWriter { return }
                if cancelRequested.withLock({ $0 }) {
                    terminateOnQueue(with: .failure(RecordingExportError.cancelled))
                    return
                }

                let stepOutcome: SampleStepOutcome = autoreleasepool {
                    guard let sampleBuffer = output.copyNextSampleBuffer() else {
                        return .eof
                    }

                    if isVideo {
                        videoFramesWritten += 1
                        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                        if pts.isValid, pts.seconds.isFinite {
                            reportProgressOnQueue(ptsSeconds: pts.seconds)
                        }
                    }

                    guard input.append(sampleBuffer) else {
                        let reason = writer.error?.localizedDescription
                            ?? reader.error?.localizedDescription
                            ?? "Failed to encode media sample during export."
                        return .failed(reason)
                    }
                    return .appended
                }

                switch stepOutcome {
                case .appended:
                    continue
                case .eof:
                    if reader.status == .failed {
                        let reason = reader.error?.localizedDescription ?? "Video decoding failed during export."
                        terminateOnQueue(with: .failure(RecordingExportError.exportFailed(reason)))
                        return
                    }
                    tracks[index].isFinished = true
                    input.markAsFinished()
                    remainingTracks -= 1
                    if remainingTracks == 0 {
                        finishWritingOnQueue()
                    }
                    return
                case let .failed(reason):
                    if cancelRequested.withLock({ $0 }) {
                        terminateOnQueue(with: .failure(RecordingExportError.cancelled))
                    } else {
                        terminateOnQueue(with: .failure(RecordingExportError.exportFailed(reason)))
                    }
                    return
                }
            }
        }

        private func reportProgressOnQueue(ptsSeconds: Double) {
            let relative = max(0.0, ptsSeconds - sessionStartTime.seconds)
            let fraction = min(max(relative / max(0.01, expectedDuration), 0.0), 0.99)
            if fraction - lastReportedProgress >= 0.01 || videoFramesWritten == 1 {
                lastReportedProgress = fraction
                onProgress?(fraction)
            }
        }

        private func finishWritingOnQueue() {
            guard !didTerminate, !isFinishingWriter else { return }
            if cancelRequested.withLock({ $0 }) {
                terminateOnQueue(with: .failure(RecordingExportError.cancelled))
                return
            }
            if reader.status == .failed {
                let reason = reader.error?.localizedDescription ?? "Video decoding failed during export."
                terminateOnQueue(with: .failure(RecordingExportError.exportFailed(reason)))
                return
            }
            guard videoFramesWritten > 0 else {
                terminateOnQueue(with: .failure(RecordingExportError.exportFailed("No video frames were rendered during export.")))
                return
            }

            if lastReportedProgress < 0.99 {
                lastReportedProgress = 0.99
                onProgress?(0.99)
            }

            if let sessionEndTime {
                writer.endSession(atSourceTime: sessionEndTime)
            }

            isFinishingWriter = true
            writer.finishWriting { [weak self] in
                guard let self else { return }
                self.pumpQueue.async {
                    self.completeFinishWritingOnQueue()
                }
            }
        }

        private func completeFinishWritingOnQueue() {
            guard !didTerminate else { return }
            didTerminate = true
            let cont = continuation
            continuation = nil

            if cancelRequested.withLock({ $0 }) {
                cont?.resume(throwing: RecordingExportError.cancelled)
                return
            }
            if writer.status == .completed {
                cont?.resume(returning: ())
            } else {
                let reason = writer.error?.localizedDescription ?? "Failed to finalize exported video."
                cont?.resume(throwing: RecordingExportError.exportFailed(reason))
            }
        }

        private func terminateOnQueue(with result: Result<Void, Error>) {
            guard !didTerminate else { return }
            if isFinishingWriter {
                // `finishWriting` is already in flight; its completion handler checks `cancelRequested`.
                return
            }
            didTerminate = true
            if reader.status == .reading {
                reader.cancelReading()
            }
            if writer.status == .writing {
                writer.cancelWriting()
            }
            let cont = continuation
            continuation = nil
            cont?.resume(with: result)
        }
    }
}
