import CoreGraphics
import Vision

/// Finds sensitive text in an image: Vision OCR, then `SensitiveTextRules` per recognised line.
/// Runs off the main actor, keeps nothing after it returns, and never logs or writes the text.
///
/// Limits: a value wrapped across two OCR lines is not joined, so each half is judged alone.
/// On tiled (larger than 4K) images, a value wider than `tileOverlap.width` that straddles a
/// vertical tile seam can be missed.
nonisolated enum SensitiveRegionDetector {
    /// Above this many pixels, OCR runs per tile. Vision silently returns little or nothing
    /// for small text on 5K-class images, while ≤ 4K frames read reliably.
    static let maxUntiledPixelCount = 3840 * 2160
    /// Target tile size before overlap is added.
    static let tileSize = CGSize(width: 2560, height: 1440)
    /// Tiles overlap so a line cut by one seam is whole in the neighbour: wide horizontally
    /// (whole tokens), at least one tall text line vertically.
    static let tileOverlap = CGSize(width: 768, height: 128)

    /// Returns one region per matched substring (character-range box, not the whole line),
    /// padded to cover the ink and clamped to the image. Throws `CancellationError` when the
    /// calling task is cancelled, including mid-request.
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
        // Tiles share the source pixels (`cropping` makes no copy) and run concurrently.
        let perTile = try await withThrowingTaskGroup(of: [SensitiveRegion].self) { group in
            for tileRect in tileRects {
                guard let tile = image.cropping(to: tileRect) else { continue }
                group.addTask {
                    try await recognise(in: tile).map {
                        SensitiveRegion(kind: $0.kind, rect: $0.rect.offsetBy(dx: tileRect.minX, dy: tileRect.minY))
                    }
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        var regions: [SensitiveRegion] = []
        for region in perTile.joined() {
            merge(SensitiveRegion(kind: region.kind, rect: padded(region.rect, within: imageBounds)), into: &regions)
        }
        // Tiles finish in any order; return reading order.
        return regions.sorted { ($0.rect.minY, $0.rect.minX) < ($1.rect.minY, $1.rect.minX) }
    }

    /// Tile rects in top-left pixel space; a single full-image rect when no tiling is needed.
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
                    x: CGFloat(column) * stepX - (column > 0 ? tileOverlap.width / 2 : 0),
                    y: CGFloat(row) * stepY - (row > 0 ? tileOverlap.height / 2 : 0),
                    width: stepX + tileOverlap.width,
                    height: stepY + tileOverlap.height
                )
                rects.append(rect.intersection(bounds))
            }
        }
        return rects
    }

    /// Unpadded regions for one image, in its own top-left pixel space.
    private static func recognise(in image: CGImage) async throws -> [SensitiveRegion] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Correction rewrites tokens toward dictionary words, which breaks keys and IBANs.
        request.usesLanguageCorrection = false
        let observations: [RecognizedTextObservation]
        do {
            observations = try await request.perform(on: image)
        } catch {
            // Vision reports a cancelled task as `VisionError.requestCancelled`.
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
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

    /// `.accurate` boxes sit about a pixel inside the ink; grow by a share of the text height.
    static func padded(_ rect: CGRect, within bounds: CGRect) -> CGRect {
        rect.insetBy(dx: -rect.height * 0.15, dy: -rect.height * 0.2).integral.intersection(bounds)
    }

    /// Same-kind hits that mostly overlap (one value seen by two tiles, possibly cut in one)
    /// collapse into their union. Neighbouring values whose padding merely touches stay apart.
    private static func merge(_ region: SensitiveRegion, into regions: inout [SensitiveRegion]) {
        func isSameValue(_ other: SensitiveRegion) -> Bool {
            guard other.kind == region.kind else { return false }
            let overlap = other.rect.intersection(region.rect)
            guard !overlap.isNull else { return false }
            let smaller = min(other.rect.width * other.rect.height, region.rect.width * region.rect.height)
            return overlap.width * overlap.height >= smaller * 0.5
        }
        if let index = regions.firstIndex(where: isSameValue) {
            regions[index] = SensitiveRegion(kind: region.kind, rect: regions[index].rect.union(region.rect))
        } else {
            regions.append(region)
        }
    }
}
