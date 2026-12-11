import AVFoundation
import CoreMedia
import Foundation

/// Builds an `AVMutableVideoComposition` backed by `RecordingVideoCompositor` for both offline export
/// and F8c live preview (`AVPlayerItem.videoComposition`).
nonisolated enum RecordingVideoCompositionBuilder {
    enum BuildError: LocalizedError, Sendable {
        case missingVideoTrack
        case invalidDuration

        var errorDescription: String? {
            switch self {
            case .missingVideoTrack: "The recording does not contain a video track."
            case .invalidDuration: "The recording duration is empty or invalid."
            }
        }
    }

    /// Loads video track geometry, duration, and nominal frame rate from `asset` off the main actor.
    @concurrent
    static func loadVideoInfo(
        for asset: AVAsset
    ) async throws -> (track: AVAssetTrack, naturalSize: CGSize, duration: CMTime, frameRate: Double) {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = tracks.first else {
            throw BuildError.missingVideoTrack
        }

        let duration = try await asset.load(.duration)
        guard duration.isValid, !duration.isIndefinite, duration.seconds.isFinite, duration.seconds > 0 else {
            throw BuildError.invalidDuration
        }

        let (naturalSize, preferredTransform, nominalRate) = try await videoTrack.load(
            .naturalSize,
            .preferredTransform,
            .nominalFrameRate
        )
        let transformed = naturalSize.applying(preferredTransform)
        let resolvedSize = CGSize(
            width: max(2.0, abs(Double(transformed.width)).rounded()),
            height: max(2.0, abs(Double(transformed.height)).rounded())
        )
        let frameRate = nominalRate > 1 ? Double(nominalRate) : 60.0
        return (videoTrack, resolvedSize, duration, frameRate)
    }

    /// Constructs an `AVMutableVideoComposition` for `videoTrack` using `renderPlan`.
    static func makeVideoComposition(
        videoTrackID: CMPersistentTrackID,
        duration: CMTime,
        renderPlan: RecordingRenderPlan,
        compositor: RecordingVideoCompositor.Type = RecordingVideoCompositor.self
    ) -> AVMutableVideoComposition {
        let instruction = RecordingVideoCompositionInstruction(
            timeRange: CMTimeRange(start: .zero, duration: duration),
            sourceTrackID: videoTrackID,
            renderPlan: renderPlan
        )

        let fps = max(1, min(120, Int(renderPlan.frameRate.rounded())))
        let composition = AVMutableVideoComposition()
        composition.customVideoCompositorClass = compositor
        composition.renderSize = renderPlan.outputSize
        composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        // Render at constant 1/fps intervals even when the VFR ScreenCaptureKit master holds static frames.
        composition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        composition.instructions = [instruction]
        return composition
    }

    /// Convenience helper for F8c live preview: creates an `AVPlayerItem` wired with `RecordingVideoCompositor`.
    @MainActor
    static func makePreviewPlayerItem(
        videoURL: URL,
        eventLog: RecordingEventLog?,
        overrideSegments: [ZoomSegment]? = nil,
        config: RecordingExportConfig
    ) async throws -> (playerItem: AVPlayerItem, renderPlan: RecordingRenderPlan) {
        let prepared = try await preparePreviewComposition(
            videoURL: videoURL,
            eventLog: eventLog,
            overrideSegments: overrideSegments,
            config: config
        )
        let videoComposition = makeVideoComposition(
            videoTrackID: prepared.trackID,
            duration: prepared.duration,
            renderPlan: prepared.renderPlan
        )
        let playerItem = AVPlayerItem(asset: AVURLAsset(url: videoURL))
        playerItem.videoComposition = videoComposition
        return (playerItem, prepared.renderPlan)
    }

    @concurrent
    private static func preparePreviewComposition(
        videoURL: URL,
        eventLog: RecordingEventLog?,
        overrideSegments: [ZoomSegment]?,
        config: RecordingExportConfig
    ) async throws -> (trackID: CMPersistentTrackID, duration: CMTime, renderPlan: RecordingRenderPlan) {
        let asset = AVURLAsset(url: videoURL)
        let info = try await loadVideoInfo(for: asset)
        let renderPlan = RecordingRenderPlan.make(
            eventLog: eventLog,
            overrideSegments: overrideSegments,
            sourceSize: info.naturalSize,
            duration: info.duration.seconds,
            frameRate: info.frameRate,
            config: config
        )
        return (info.track.trackID, info.duration, renderPlan)
    }
}
