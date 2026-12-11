import CoreGraphics
import Foundation
import Vision

/// Finds sensitive text in an image: Vision OCR, then `SensitiveTextRules` per recognised line.
/// Runs off the main actor, keeps nothing after it returns, and never logs or writes the text.
///
/// Limits:
/// - A value wrapped across two OCR lines is not joined, so each half is judged alone.
/// - On tiled images, a value wider than `tileOverlap.width` (768 px) that straddles a vertical
///   tile seam can be missed.
/// - Text under about 18 px on 5K-class captures (8 pt @2x) can still be missed.
/// - Vision's Swift API can't abort a running request. On cancellation no new tile starts, a
///   scan still queued for a tile permit stops waiting at once, and the call throws
///   `CancellationError` once its own in-flight tiles (at most `maxConcurrentTiles`, about
///   0.1–0.3 s each) finish; their results are dropped. A process-wide gate keeps in-flight Vision
///   tiles at `maxConcurrentTiles` across all scans, cancelled ones included.
nonisolated enum SensitiveRegionDetector {
    /// Above this many pixels, OCR runs per tile. Vision silently drops small text on one-pass
    /// frames from about 3K up (3456×2234 at 16–20 px reads 0–1 of 3 values, with stray hits from
    /// garbled digits), while 2560×1600 and smaller read reliably.
    static let maxUntiledPixelCount = 2560 * 1600
    /// Target tile size before overlap is added.
    static let tileSize = CGSize(width: 2560, height: 1440)
    /// Neighbouring tiles share this much, so a value cut by one seam is whole in the next:
    /// wide horizontally (whole tokens), more than one tall text line vertically.
    static let tileOverlap = CGSize(width: 768, height: 128)
    /// Vision tile requests in flight at once, per scan and process-wide. More adds peak memory
    /// without speed (Vision saturates).
    static let maxConcurrentTiles = 4

    /// Returns one region per matched substring (character-range box, not the whole line),
    /// padded to cover the ink and clamped to the image, in reading order. Throws
    /// `CancellationError` when the calling task is cancelled (see the limits above).
    @concurrent
    static func regions(in image: CGImage) async throws -> [SensitiveRegion] {
        let imageBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        try Task.checkCancellation()
        let tileRects = tiles(for: imageBounds.size)
        guard tileRects.count > 1 else {
            return try await recognise(in: image).map {
                SensitiveRegion(kind: $0.kind, rect: padded($0.rect, within: imageBounds))
            }
        }
        // Sliding window: at most `maxConcurrentTiles` requests; tiles share the source pixels
        // (`cropping` makes no copy). Nothing new starts once the task is cancelled.
        let hits = try await withThrowingTaskGroup(of: [TileHit].self) { group in
            var pending = tileRects[...]
            var hits: [TileHit] = []
            func startNext() throws {
                try Task.checkCancellation()
                guard let tileRect = pending.popFirst() else { return }
                guard let tile = image.cropping(to: tileRect) else { return try startNext() }
                group.addTask {
                    try await recognise(in: tile).map { region in
                        let rect = region.rect.offsetBy(dx: tileRect.minX, dy: tileRect.minY)
                        return TileHit(
                            region: SensitiveRegion(kind: region.kind, rect: rect),
                            seamDistance: seamDistance(of: rect, in: tileRect, imageBounds: imageBounds)
                        )
                    }
                }
            }
            for _ in 0..<maxConcurrentTiles { try startNext() }
            while let tileHits = try await group.next() {
                hits += tileHits
                try startNext()
            }
            return hits
        }
        // A value inside a tile overlap is found twice (once possibly cut at a seam): keep the
        // copy furthest from its tile's seams, then pad.
        var kept: [TileHit] = []
        for hit in hits.sorted(by: { $0.seamDistance > $1.seamDistance })
            where !kept.contains(where: { isSameValue($0.region, hit.region) }) {
            kept.append(hit)
        }
        return kept
            .map { SensitiveRegion(kind: $0.region.kind, rect: padded($0.region.rect, within: imageBounds)) }
            .sorted { ($0.rect.minY, $0.rect.minX) < ($1.rect.minY, $1.rect.minX) }
    }

    /// Tile rects in top-left pixel space; a single full-image rect when no tiling is needed.
    /// Each seam sits in the middle of a `tileOverlap`-sized band shared by both tiles.
    static func tiles(for size: CGSize) -> [CGRect] {
        let bounds = CGRect(origin: .zero, size: size)
        guard size.width * size.height > CGFloat(maxUntiledPixelCount) else { return [bounds] }
        let columns = max(1, Int((size.width / tileSize.width).rounded(.up)))
        let rows = max(1, Int((size.height / tileSize.height).rounded(.up)))
        let stepX = (size.width / CGFloat(columns)).rounded(.up)
        let stepY = (size.height / CGFloat(rows)).rounded(.up)
        var rects: [CGRect] = []
        for row in 0..<rows {
            for column in 0..<columns {
                let rect = CGRect(
                    x: CGFloat(column) * stepX - tileOverlap.width / 2,
                    y: CGFloat(row) * stepY - tileOverlap.height / 2,
                    width: stepX + tileOverlap.width,
                    height: stepY + tileOverlap.height
                )
                rects.append(rect.intersection(bounds))
            }
        }
        return rects
    }

    private struct TileHit {
        let region: SensitiveRegion
        /// Distance from the hit to the nearest edge of its tile that is a seam (not an image edge).
        let seamDistance: CGFloat
    }

    private static func seamDistance(of rect: CGRect, in tile: CGRect, imageBounds: CGRect) -> CGFloat {
        var distances: [CGFloat] = []
        if tile.minX > imageBounds.minX { distances.append(rect.minX - tile.minX) }
        if tile.maxX < imageBounds.maxX { distances.append(tile.maxX - rect.maxX) }
        if tile.minY > imageBounds.minY { distances.append(rect.minY - tile.minY) }
        if tile.maxY < imageBounds.maxY { distances.append(tile.maxY - rect.maxY) }
        return distances.min() ?? .greatestFiniteMagnitude
    }

    /// Same kind and mostly overlapping: one value seen by two tiles. Neighbouring values whose
    /// boxes merely touch stay apart.
    private static func isSameValue(_ lhs: SensitiveRegion, _ rhs: SensitiveRegion) -> Bool {
        guard lhs.kind == rhs.kind else { return false }
        let overlap = lhs.rect.intersection(rhs.rect)
        guard !overlap.isNull else { return false }
        let smaller = min(lhs.rect.width * lhs.rect.height, rhs.rect.width * rhs.rect.height)
        return overlap.width * overlap.height >= smaller * 0.5
    }

    /// Unpadded regions for one image, in its own top-left pixel space.
    private static func recognise(in image: CGImage) async throws -> [SensitiveRegion] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Correction rewrites tokens toward dictionary words, which breaks keys and IBANs.
        request.usesLanguageCorrection = false
        // Vision keeps working after a cancelled `perform` returns, so the request runs in its
        // own task (not cancelled with ours) that holds a process-wide permit until Vision is done.
        // Cancelled scans therefore count against new ones, and at most `maxConcurrentTiles`
        // requests ever run at once.
        try await tileGate.acquire()
        if Task.isCancelled {
            await tileGate.release()
            throw CancellationError()
        }
        let work = Task { [request] () -> Result<[RecognizedTextObservation], any Error> in
            let result: Result<[RecognizedTextObservation], any Error>
            do {
                result = .success(try await request.perform(on: image))
            } catch {
                result = .failure(error)
            }
            await tileGate.release()
            return result
        }
        let observations = try await work.value.get()
        try Task.checkCancellation()

        let size = CGSize(width: image.width, height: image.height)
        var regions: [SensitiveRegion] = []
        for observation in observations {
            guard let candidate = observation.topCandidates(1).first else { continue }
            for match in SensitiveTextRules.matches(in: candidate.string) {
                guard let box = candidate.boundingBox(for: match.range) else { continue }
                let rect = box.boundingBox.toImageCoordinates(size, origin: .upperLeft)
                regions.append(SensitiveRegion(kind: match.kind, rect: rect))
            }
        }
        return regions
    }

    private static let tileGate = TileGate(permits: maxConcurrentTiles)

    /// Async counting semaphore shared by every scan in the process. Waiting is cancellable:
    /// a cancelled waiter leaves the queue and throws `CancellationError`.
    private actor TileGate {
        private var available: Int
        private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

        init(permits: Int) { available = permits }

        func acquire() async throws {
            if available > 0 {
                available -= 1
                return
            }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await enqueue(id)
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
        }

        private func enqueue(_ id: UUID) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append((id, continuation))
                }
            }
        }

        func release() {
            if waiters.isEmpty {
                available += 1
            } else {
                waiters.removeFirst().continuation.resume()
            }
        }

        private func cancelWaiter(_ id: UUID) {
            guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
            waiters.remove(at: index).continuation.resume(throwing: CancellationError())
        }
    }

    /// `.accurate` boxes sit about a pixel inside the ink; grow by a share of the text height.
    static func padded(_ rect: CGRect, within bounds: CGRect) -> CGRect {
        rect.insetBy(dx: -rect.height * 0.15, dy: -rect.height * 0.2).integral.intersection(bounds)
    }
}
