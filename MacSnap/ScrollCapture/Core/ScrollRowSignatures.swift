import Accelerate
import Foundation

/// Downsampled per-row signatures of an RGBA8 frame: each row is cut into up to 64 column buckets
/// and each bucket stores the sum of its channel values. Two rows match when every bucket differs
/// by at most the tolerance, so small noise doesn't break a match but different rows don't collide.
nonisolated struct ScrollRowSignatures: Sendable {
    static let maxBucketCount = 64

    let height: Int
    let bucketCount: Int
    /// `height * bucketCount` bucket sums, row-major.
    private let buckets: [Float]
    /// Sum of each row's buckets; a one-number pre-check before comparing buckets.
    private let totals: [Float]
    /// Largest allowed difference per bucket.
    private let thresholds: [Float]
    private let totalThreshold: Float

    /// - Parameter rgba: tightly packed RGBA8 rows (`width * 4` bytes each).
    init(rgba: UnsafeRawBufferPointer, width: Int, height: Int, tolerance: Double) {
        let bucketCount = min(Self.maxBucketCount, width)
        let channels = width * 4
        let edges = (0...bucketCount).map { $0 * width / bucketCount }
        var buckets = [Float](repeating: 0, count: height * bucketCount)
        var totals = [Float](repeating: 0, count: height)
        var rowFloats = [Float](repeating: 0, count: channels)
        let base = rgba.bindMemory(to: UInt8.self).baseAddress!
        rowFloats.withUnsafeMutableBufferPointer { row in
            buckets.withUnsafeMutableBufferPointer { out in
                for y in 0..<height {
                    // Sums stay below 2^24, so Float holds them exactly.
                    vDSP_vfltu8(base + y * channels, 1, row.baseAddress!, 1, vDSP_Length(channels))
                    let rowOut = out.baseAddress! + y * bucketCount
                    for b in 0..<bucketCount {
                        let start = edges[b] * 4
                        vDSP_sve(row.baseAddress! + start, 1, rowOut + b, vDSP_Length(edges[b + 1] * 4 - start))
                    }
                    vDSP_sve(rowOut, 1, &totals[y], vDSP_Length(bucketCount))
                }
            }
        }
        self.height = height
        self.bucketCount = bucketCount
        self.buckets = buckets
        self.totals = totals
        // Tolerance applies to the three color channels of every pixel in the bucket.
        self.thresholds = (0..<bucketCount).map { Float(Double(edges[$0 + 1] - edges[$0]) * 3 * tolerance) }
        self.totalThreshold = thresholds.reduce(0, +)
    }

    /// Number of rows that are equal at the top (`fromTop`) or bottom of both frames, stopping at the first difference.
    func matchingEdgeRows(with other: ScrollRowSignatures, fromTop: Bool) -> Int {
        withRowMatcher(other) { rowMatches in
            var count = 0
            while count < height {
                let row = fromTop ? count : height - 1 - count
                guard rowMatches(row, row) else { break }
                count += 1
            }
            return count
        }
    }

    /// Scroll delta `d` (rows) for which this frame's rows `top + d + i` best match `current` rows `top + i`
    /// inside `count` content rows. Fewest mismatched rows wins, then the smallest `d`. `nil` if none fits.
    func bestScrollDelta(to current: ScrollRowSignatures, top: Int, count: Int, config: ScrollStitcherConfig) -> Int? {
        let maxDelta = count - max(1, config.minimumOverlapRows)
        guard maxDelta >= 0 else { return nil }
        return withRowMatcher(current) { rowMatches in
            var best: (delta: Int, mismatches: Int)?
            // ponytail: brute force over every delta with early exit; fine for screen-sized frames,
            // switch to anchor-row candidates if very tall frames with long blank runs get slow.
            for delta in 0...maxDelta {
                let overlap = count - delta
                var limit = Int(Double(overlap) * config.maxMismatchedRowFraction)
                if let best { limit = min(limit, best.mismatches - 1) }
                var mismatches = 0
                var i = 0
                while i < overlap, mismatches <= limit {
                    if !rowMatches(top + delta + i, top + i) { mismatches += 1 }
                    i += 1
                }
                guard mismatches <= limit else { continue }
                best = (delta, mismatches)
                if mismatches == 0 { break }
            }
            return best?.delta
        }
    }

    /// Runs `body` with a `(row in self, row in other) -> Bool` matcher over raw pointers, so the
    /// hot comparison loop skips per-call array access overhead.
    private func withRowMatcher<T>(_ other: ScrollRowSignatures, _ body: ((Int, Int) -> Bool) -> T) -> T {
        buckets.withUnsafeBufferPointer { a in
            other.buckets.withUnsafeBufferPointer { b in
                totals.withUnsafeBufferPointer { ta in
                    other.totals.withUnsafeBufferPointer { tb in
                        thresholds.withUnsafeBufferPointer { t in
                            let a = a.baseAddress!, b = b.baseAddress!, ta = ta.baseAddress!, tb = tb.baseAddress!
                            let t = t.baseAddress!
                            let bucketCount = bucketCount
                            let totalThreshold = totalThreshold
                            return body { row, otherRow in
                                guard abs(ta[row] - tb[otherRow]) <= totalThreshold else { return false }
                                let ra = a + row * bucketCount
                                let rb = b + otherRow * bucketCount
                                var k = 0
                                while k < bucketCount {
                                    if abs(ra[k] - rb[k]) > t[k] { return false }
                                    k += 1
                                }
                                return true
                            }
                        }
                    }
                }
            }
        }
    }
}
