import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import Observation

/// Lazily decoded filmstrip frames for a zoomed-in timeline.
///
/// Only the tiles under the visible window are requested. Requests are debounced, so a fling that keeps
/// moving the visible window decodes nothing until scrolling settles. Batches run one at a time on a
/// single generator per URL; a newer request cancels the running batch (including its in-flight decode)
/// before the next starts. Frames live in a count-capped `NSCache`. Everything is released by
/// `cancelAll()` when the editor's timeline goes away, so nothing is held or running while idle.
@Observable
final class RecordingTimelineFrameCache {
    static let countLimit = 120
    /// Quiet period after the last request before decoding starts (flings re-request every tile quantum).
    static let debounce: Duration = .milliseconds(120)

    nonisolated struct Request: Equatable, Sendable {
        let url: URL
        let times: [Double]
        let tolerance: Double
        let maxPixelSize: CGSize
    }

    /// Owns one `AVAssetImageGenerator` per source URL.
    ///
    /// `@unchecked Sendable`: the generator is configured and used only by the cache's batch task, and
    /// batches are serialized (each awaits the previous one first). The one cross-thread call is
    /// `cancelAllCGImageGeneration()`, which AVFoundation supports from any thread.
    nonisolated final class Generator: @unchecked Sendable {
        let url: URL
        let imageGenerator: AVAssetImageGenerator

        init(url: URL) {
            self.url = url
            imageGenerator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            imageGenerator.appliesPreferredTrackTransform = true
        }
    }

    /// Bumped whenever a frame lands. Every visible tile reads it, so each landing frame re-renders the
    /// visible tiles (a few dozen cheap image views at most), not the filmstrip or timeline.
    private(set) var revision = 0

    @ObservationIgnored private let cache: NSCache<NSNumber, CGImage> = {
        let cache = NSCache<NSNumber, CGImage>()
        cache.countLimit = RecordingTimelineFrameCache.countLimit
        return cache
    }()
    @ObservationIgnored private var batchTask: Task<Void, Never>?
    @ObservationIgnored private var lastRequest: Request?
    @ObservationIgnored private var generator: Generator?
    /// Number of `AVAssetImageGenerator` decodes started (tests).
    @ObservationIgnored private(set) var decodeCount = 0

    /// Cached frame for `time` (keyed to the millisecond), registering an observation dependency.
    func image(at time: Double) -> CGImage? {
        _ = revision
        return cache.object(forKey: Self.key(time))
    }

    /// Requests frames for exactly `times`. Supersedes (cancels) any pending or running batch.
    func request(_ request: Request) {
        guard request != lastRequest else { return }
        lastRequest = request
        if generator?.url != request.url {
            cache.removeAllObjects()
            generator = Generator(url: request.url)
        }
        let previous = batchTask
        previous?.cancel()
        let missing = request.times.filter { cache.object(forKey: Self.key($0)) == nil }
        guard !missing.isEmpty, let generator else {
            batchTask = nil
            return
        }
        batchTask = Task { [weak self] in
            await previous?.value
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled else { return }
            await Self.decode(missing, request: request, with: generator) { time, image in
                guard let self, !Task.isCancelled, self.generator === generator else { return }
                self.store(image, at: time)
            } onStart: {
                self?.decodeCount += 1
            }
        }
    }

    /// Stops decoding but keeps cached frames (the strip left dense mode, e.g. back to Fit).
    func cancelPending() {
        batchTask?.cancel()
        batchTask = nil
        lastRequest = nil
    }

    /// Stops decoding and drops every cached frame and the generator (editor closing).
    func cancelAll() {
        cancelPending()
        generator = nil
        cache.removeAllObjects()
    }

    /// Waits for the running batch (tests only).
    func waitForPendingFrames() async {
        await batchTask?.value
    }

    @concurrent
    private static func decode(
        _ times: [Double],
        request: Request,
        with generator: Generator,
        deliver: @MainActor (Double, CGImage) -> Void,
        onStart: @MainActor () -> Void
    ) async {
        let imageGenerator = generator.imageGenerator
        imageGenerator.maximumSize = request.maxPixelSize
        let tolerance = CMTime(seconds: max(0.01, request.tolerance), preferredTimescale: 600)
        imageGenerator.requestedTimeToleranceBefore = tolerance
        imageGenerator.requestedTimeToleranceAfter = tolerance
        for time in times {
            if Task.isCancelled { return }
            await onStart()
            let image = await withTaskCancellationHandler {
                try? await imageGenerator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
            } onCancel: {
                generator.imageGenerator.cancelAllCGImageGeneration()
            }
            guard let image else { continue }
            await deliver(time, image)
        }
    }

    private func store(_ image: CGImage, at time: Double) {
        cache.setObject(image, forKey: Self.key(time))
        revision &+= 1
    }

    private static func key(_ time: Double) -> NSNumber {
        NSNumber(value: Int64((time * 1000).rounded()))
    }
}
