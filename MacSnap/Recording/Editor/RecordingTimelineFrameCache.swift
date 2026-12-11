import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import Observation

/// Lazily decoded filmstrip frames for a zoomed-in timeline.
///
/// Only the tiles under the visible window are requested; a new request cancels the previous batch, so
/// tiles that scroll out stop decoding. Frames live in a count-capped `NSCache`. The image generator
/// exists only inside a running batch, so nothing is held or running while idle, and everything is
/// released with the cache when the editor's timeline goes away.
@Observable
final class RecordingTimelineFrameCache {
    static let countLimit = 120

    nonisolated struct Request: Equatable, Sendable {
        let url: URL
        let times: [Double]
        let tolerance: Double
        let maxPixelSize: CGSize
    }

    /// Bumped whenever a frame lands, so tiles showing placeholders re-render.
    private(set) var revision = 0

    @ObservationIgnored private let cache: NSCache<NSNumber, CGImage> = {
        let cache = NSCache<NSNumber, CGImage>()
        cache.countLimit = RecordingTimelineFrameCache.countLimit
        return cache
    }()
    @ObservationIgnored private var batchTask: Task<Void, Never>?
    @ObservationIgnored private var lastRequest: Request?
    @ObservationIgnored private var cachedURL: URL?

    /// Cached frame for `time` (keyed to the millisecond), registering an observation dependency.
    func image(at time: Double) -> CGImage? {
        _ = revision
        return cache.object(forKey: Self.key(time))
    }

    /// Requests frames for exactly `times`, cancelling any batch for tiles no longer visible.
    func request(_ request: Request) {
        guard request != lastRequest else { return }
        lastRequest = request
        if cachedURL != request.url {
            cache.removeAllObjects()
            cachedURL = request.url
        }
        batchTask?.cancel()
        let missing = request.times.filter { cache.object(forKey: Self.key($0)) == nil }
        guard !missing.isEmpty else {
            batchTask = nil
            return
        }
        batchTask = Task { @concurrent [weak self] in
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: request.url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = request.maxPixelSize
            let tolerance = CMTime(seconds: max(0.01, request.tolerance), preferredTimescale: 600)
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance
            for time in missing {
                if Task.isCancelled { return }
                let image = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
                guard let image, !Task.isCancelled else { continue }
                await MainActor.run {
                    self?.store(image, at: time)
                }
            }
        }
    }

    /// Stops decoding and drops every cached frame (editor closing).
    func cancelAll() {
        batchTask?.cancel()
        batchTask = nil
        lastRequest = nil
        cache.removeAllObjects()
    }

    /// Waits for the running batch (tests only).
    func waitForPendingFrames() async {
        await batchTask?.value
    }

    private func store(_ image: CGImage, at time: Double) {
        cache.setObject(image, forKey: Self.key(time))
        revision &+= 1
    }

    private static func key(_ time: Double) -> NSNumber {
        NSNumber(value: Int64((time * 1000).rounded()))
    }

    isolated deinit {
        batchTask?.cancel()
    }
}
