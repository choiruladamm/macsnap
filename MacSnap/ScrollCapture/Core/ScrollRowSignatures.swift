import Accelerate
import Foundation

/// Downsampled per-row signatures of an RGBA8 frame. Each row is cut into up to 64 column buckets
/// holding the bucket's mean channel value. Two rows match when nearly all buckets agree within the
/// tolerance, so noise and narrow changing columns (scrollbar thumb, caret) don't break a match.
nonisolated struct ScrollRowSignatures: Sendable {
    /// How the previous frame's content lines up with the current frame's.
    enum Overlap: Equatable, Sendable {
        /// Current row `r` shows what previous row `r + delta` showed.
        case delta(Int)
        /// Blank or repeating overlap: no single delta is clearly best.
        case ambiguous
        /// Nothing lines up.
        case none

        var isDelta: Bool {
            if case .delta = self { return true }
            return false
        }
    }

    static let maxBucketCount = 64

    let height: Int
    let bucketCount: Int
    /// `height * bucketCount` bucket means, row-major.
    private let buckets: [Float]
    /// Rows with visible detail; flat-colored rows match anything flat of that color and prove nothing.
    private let informative: [Bool]
    private let threshold: Float
    private let maxMismatchedBuckets: Int

    /// - Parameter rgba: tightly packed RGBA8 rows (`width * 4` bytes each).
    init(rgba: UnsafeRawBufferPointer, width: Int, height: Int, config: ScrollStitcherConfig) {
        let bucketCount = min(Self.maxBucketCount, width)
        let channels = width * 4
        let edges = (0...bucketCount).map { $0 * width / bucketCount }
        let maxMismatchedBuckets = Int(Double(bucketCount) * config.maxMismatchedBucketFraction)
        // The mean runs over all four channels; alpha stays put, so a per-color-channel tolerance
        // spread over RGBA is three quarters of it.
        let threshold = Float(config.rowTolerance * 0.75)
        var buckets = [Float](repeating: 0, count: height * bucketCount)
        var informative = [Bool](repeating: false, count: height)
        var rowFloats = [Float](repeating: 0, count: channels)
        let base = rgba.bindMemory(to: UInt8.self).baseAddress!
        rowFloats.withUnsafeMutableBufferPointer { row in
            buckets.withUnsafeMutableBufferPointer { out in
                for y in 0..<height {
                    vDSP_vfltu8(base + y * channels, 1, row.baseAddress!, 1, vDSP_Length(channels))
                    let rowOut = out.baseAddress! + y * bucketCount
                    for b in 0..<bucketCount {
                        let start = edges[b] * 4
                        vDSP_meanv(row.baseAddress! + start, 1, rowOut + b, vDSP_Length(edges[b + 1] * 4 - start))
                    }
                    // Flat if nearly every bucket equals the first or the middle bucket.
                    var flat = false
                    for reference in [rowOut[0], rowOut[bucketCount / 2]] where !flat {
                        var differing = 0
                        for b in 0..<bucketCount where abs(rowOut[b] - reference) > threshold { differing += 1 }
                        flat = differing <= maxMismatchedBuckets
                    }
                    informative[y] = !flat
                }
            }
        }
        self.height = height
        self.bucketCount = bucketCount
        self.buckets = buckets
        self.informative = informative
        self.threshold = threshold
        self.maxMismatchedBuckets = maxMismatchedBuckets
    }

    /// Finds the scroll delta between this (previous) frame and `current`, comparing only rows
    /// `top..<bottom` (sticky rows outside are skipped). Evidence comes from detailed rows that moved
    /// (didn't stay put between the frames), so sticky bars can't vote for "no scroll". Each delta
    /// scores matched evidence rows minus mismatched rows; a clear winner is returned, while a near-tie
    /// between far-apart deltas or an overlap without evidence is `.ambiguous`. `hint` (usually the
    /// last delta) is tried first so the rest can be pruned early.
    func overlap(
        with current: ScrollRowSignatures, top: Int, bottom: Int, hint: Int?, config: ScrollStitcherConfig
    ) -> Overlap {
        let count = bottom - top
        let minimumOverlap = max(1, config.minimumOverlapRows)
        guard count >= minimumOverlap else { return .none }
        let maxDelta = count - minimumOverlap
        let minimumEvidence = max(1, config.minimumEvidenceRows)

        struct Candidate {
            let delta: Int
            let mismatches: Int
            let evidence: Int
            var score: Int { evidence - mismatches }
            /// How close another delta's score may come before the match counts as ambiguous.
            var margin: Int { max(4, evidence / 4) }
        }

        return withRowAccess(current) { rows in
            // Content rows (relative to `top`) with detail that changed between the frames.
            var moving = [Bool](repeating: false, count: count)
            var movingRows: [Int] = []
            for i in 0..<count where rows.informative(top + i) && !rows.match(top + i, top + i) {
                moving[i] = true
                movingRows.append(i)
            }
            // Moving rows from relative row i to the end, to bound the evidence still reachable.
            var movingFrom = [Int](repeating: 0, count: count + 1)
            for i in stride(from: count - 1, through: 0, by: -1) {
                movingFrom[i] = movingFrom[i + 1] + (moving[i] ? 1 : 0)
            }

            var best: Candidate?
            var contenders: [Candidate] = []

            func evaluate(_ delta: Int) {
                let overlap = count - delta
                // Coarse pass: up to 16 evenly spread moving rows must mostly match.
                let available = movingFrom[0] - movingFrom[overlap]
                guard available >= minimumEvidence else { return }
                let samples = min(16, available)
                var sampleMisses = 0
                for k in 0..<samples {
                    let i = movingRows[k * available / samples]
                    if !rows.match(top + delta + i, top + i) {
                        sampleMisses += 1
                        if sampleMisses * 2 > samples { return }
                    }
                }

                let allowance = Int(Double(overlap) * config.maxMismatchedRowFraction)
                let floor = best.map { $0.score - $0.margin }
                var mismatches = 0
                var evidence = 0
                for i in 0..<overlap {
                    if rows.match(top + delta + i, top + i) {
                        if moving[i] { evidence += 1 }
                    } else {
                        mismatches += 1
                        if mismatches > allowance { return }
                        if let floor, evidence + movingFrom[i + 1] - movingFrom[overlap] - mismatches < floor {
                            return
                        }
                    }
                }
                guard evidence >= minimumEvidence else { return }
                let candidate = Candidate(delta: delta, mismatches: mismatches, evidence: evidence)
                contenders.append(candidate)
                if best == nil || candidate.score > best!.score { best = candidate }
            }

            if maxDelta >= 1 {
                if let hint, (1...maxDelta).contains(hint) { evaluate(hint) }
                // ponytail: every delta gets the coarse pass; fine for screen-sized frames,
                // add a downsampled-rows pass first if very tall frames get slow.
                for delta in 1...maxDelta where delta != hint { evaluate(delta) }
            }

            if let best {
                let rivalled = contenders.contains {
                    abs($0.delta - best.delta) > config.ambiguityRadiusRows && $0.score >= best.score - best.margin
                }
                return rivalled ? .ambiguous : .delta(best.delta)
            }
            // Nothing scrolled into place: same content (allowing a few changed rows), or no evidence at all.
            var unchanged = 0
            var detailed = 0
            for i in 0..<count where rows.informative(top + i) {
                detailed += 1
                if !moving[i] { unchanged += 1 }
            }
            let allowance = Int(Double(count) * config.maxMismatchedRowFraction)
            if unchanged >= minimumEvidence, detailed - unchanged <= allowance { return .delta(0) }
            return movingRows.count < minimumEvidence ? .ambiguous : .none
        }
    }

    /// Sticky rows once `delta` is known: rows near the top / bottom of the overlap that don't follow
    /// the scroll. Over-counting only swaps in the newer pixels for the same page rows, so it's safe.
    func stickyRows(with current: ScrollRowSignatures, delta: Int) -> (header: Int, footer: Int) {
        let overlap = height - delta
        let zone = min(height / 3, overlap / 2)
        return withRowAccess(current) { rows in
            var header = 0
            var footer = 0
            for i in 0..<zone where !rows.match(delta + i, i) { header = i + 1 }
            for i in 0..<zone where !rows.match(height - 1 - i, overlap - 1 - i) { footer = i + 1 }
            return (header, footer)
        }
    }

    /// Pointer-based row access, so the hot comparison loop skips per-call array overhead.
    private struct RowAccess {
        let match: (_ previousRow: Int, _ currentRow: Int) -> Bool
        let informative: (_ currentRow: Int) -> Bool
    }

    private func withRowAccess<T>(_ current: ScrollRowSignatures, _ body: (RowAccess) -> T) -> T {
        buckets.withUnsafeBufferPointer { a in
            current.buckets.withUnsafeBufferPointer { b in
                current.informative.withUnsafeBufferPointer { info in
                    let a = a.baseAddress!, b = b.baseAddress!, info = info.baseAddress!
                    let bucketCount = bucketCount
                    let threshold = threshold
                    let maxMismatchedBuckets = maxMismatchedBuckets
                    return body(RowAccess(
                        match: { previousRow, currentRow in
                            let ra = a + previousRow * bucketCount
                            let rb = b + currentRow * bucketCount
                            var differing = 0
                            var k = 0
                            while k < bucketCount {
                                if abs(ra[k] - rb[k]) > threshold {
                                    differing += 1
                                    if differing > maxMismatchedBuckets { return false }
                                }
                                k += 1
                            }
                            return true
                        },
                        informative: { info[$0] }
                    ))
                }
            }
        }
    }
}
