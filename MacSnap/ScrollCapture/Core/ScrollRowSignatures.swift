import Accelerate
import Foundation

/// Downsampled per-row signatures of an RGBA8 frame. Each row is cut into up to 64 column buckets
/// holding the bucket's mean channel value, plus the row's background value and a mask of the
/// buckets that carry detail (differ from the background). Rows are compared on detail buckets only.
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
    /// Each row's background (most common bucket value).
    private let backgrounds: [Float]
    /// Bit `b` set when bucket `b` differs from the row's background. Zero means a flat row.
    private let detailMasks: [UInt64]
    private let threshold: Float
    private let mismatchedBucketFraction: Double

    /// - Parameter rgba: tightly packed RGBA8 rows (`width * 4` bytes each).
    init(rgba: UnsafeRawBufferPointer, width: Int, height: Int, config: ScrollStitcherConfig) {
        let matchedWidth = max(1, width - config.ignoredTrailingWidth(frameWidth: width))
        let bucketCount = min(Self.maxBucketCount, matchedWidth)
        let channels = width * 4
        let edges = (0...bucketCount).map { $0 * matchedWidth / bucketCount }
        // The mean runs over all four channels; alpha stays put, so a per-color-channel tolerance
        // spread over RGBA is three quarters of it.
        let threshold = Float(config.rowTolerance * 0.75)
        var buckets = [Float](repeating: 0, count: height * bucketCount)
        var backgrounds = [Float](repeating: 0, count: height)
        var detailMasks = [UInt64](repeating: 0, count: height)
        var rowFloats = [Float](repeating: 0, count: channels)
        let base = rgba.bindMemory(to: UInt8.self).baseAddress!
        rowFloats.withUnsafeMutableBufferPointer { row in
            buckets.withUnsafeMutableBufferPointer { out in
                for y in 0..<height {
                    vDSP_vfltu8(base + y * channels, 1, row.baseAddress!, 1, vDSP_Length(edges[bucketCount] * 4))
                    let rowOut = out.baseAddress! + y * bucketCount
                    for b in 0..<bucketCount {
                        let start = edges[b] * 4
                        vDSP_meanv(row.baseAddress! + start, 1, rowOut + b, vDSP_Length(edges[b + 1] * 4 - start))
                    }
                    // Background: whichever of the first, middle and last bucket most others agree with.
                    var background = rowOut[0]
                    var bestAgreeing = -1
                    for referenceIndex in [0, bucketCount / 2, bucketCount - 1] {
                        let reference = rowOut[referenceIndex]
                        var agreeing = 0
                        var b = 0
                        while b < bucketCount {
                            if abs(rowOut[b] - reference) <= threshold { agreeing += 1 }
                            b += 1
                        }
                        if agreeing > bestAgreeing {
                            bestAgreeing = agreeing
                            background = reference
                        }
                        if agreeing == bucketCount { break }
                    }
                    var mask: UInt64 = 0
                    if bestAgreeing < bucketCount {
                        var b = 0
                        while b < bucketCount {
                            if abs(rowOut[b] - background) > threshold { mask |= 1 << UInt64(b) }
                            b += 1
                        }
                    }
                    backgrounds[y] = background
                    detailMasks[y] = mask
                }
            }
        }
        self.height = height
        self.bucketCount = bucketCount
        self.buckets = buckets
        self.backgrounds = backgrounds
        self.detailMasks = detailMasks
        self.threshold = threshold
        self.mismatchedBucketFraction = config.maxMismatchedBucketFraction
    }

    /// Finds the scroll delta between this (previous) frame and `current`, comparing only rows
    /// `top..<bottom` (sticky rows outside are skipped). Evidence comes from detail rows that moved
    /// (didn't stay put between the frames), so sticky bars can't vote for "no scroll". Each delta
    /// scores matched evidence rows minus mismatched rows; a clear winner is returned, while a near-tie
    /// between far-apart deltas or an overlap that is consistent but blank is `.ambiguous`. `hint`
    /// (usually the last delta) is tried first so the rest can be pruned early.
    func overlap(
        with current: ScrollRowSignatures, top: Int, bottom: Int, hint: Int?, config: ScrollStitcherConfig
    ) -> Overlap {
        let count = bottom - top
        let minimumOverlap = config.minimumOverlap(frameHeight: height)
        let minimumEvidence = config.minimumEvidence(frameHeight: height)
        guard count >= minimumOverlap else { return .none }
        let maxDelta = count - minimumOverlap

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
            var detailed = 0
            for i in 0..<count where rows.informative(top + i) {
                detailed += 1
                if !rows.match(top + i, top + i) {
                    moving[i] = true
                    movingRows.append(i)
                }
            }
            // Moving rows from relative row i to the end, to bound the evidence still reachable.
            var movingFrom = [Int](repeating: 0, count: count + 1)
            for i in stride(from: count - 1, through: 0, by: -1) {
                movingFrom[i] = movingFrom[i + 1] + (moving[i] ? 1 : 0)
            }

            var best: Candidate?
            var contenders: [Candidate] = []
            var mismatchRows: [Int] = []
            /// Some delta lines up without contradiction but has too little detail to prove it.
            var blankFit = false

            func evaluate(_ delta: Int) {
                let overlap = count - delta
                let available = movingFrom[0] - movingFrom[overlap]
                if available >= minimumEvidence {
                    // Coarse pass: up to 16 evenly spread moving rows must mostly match.
                    let samples = min(16, available)
                    var sampleMisses = 0
                    for k in 0..<samples {
                        let i = movingRows[k * available / samples]
                        if !rows.match(top + delta + i, top + i) {
                            sampleMisses += 1
                            if sampleMisses * 2 > samples { return }
                        }
                    }
                } else if blankFit {
                    return
                }

                // Sticky or overlay bars sit in bands touching the top or bottom edge; only those bands
                // may hold many mismatches. Rows in between must line up (a few may not: a caret).
                let bandBudget = Int(Double(overlap) * config.maxMismatchedRowFraction)
                let interiorFloor = max(2, Int(Double(overlap) * config.maxInteriorMismatchedRowFraction))
                let floor = available >= minimumEvidence ? best.map { $0.score - $0.margin } : nil
                var mismatches = 0
                var evidence = 0
                mismatchRows.removeAll(keepingCapacity: true)
                for i in 0..<overlap {
                    if rows.match(top + delta + i, top + i) {
                        if moving[i] { evidence += 1 }
                    } else {
                        mismatches += 1
                        mismatchRows.append(i)
                        if mismatches > bandBudget { return }
                        if let floor, evidence + movingFrom[i + 1] - movingFrom[overlap] - mismatches < floor {
                            return
                        }
                    }
                }
                guard evidence >= minimumEvidence else {
                    if Self.interiorMismatches(mismatchRows, overlap: overlap, bandBudget: bandBudget) <= interiorFloor {
                        blankFit = true
                    }
                    return
                }
                let interior = Self.interiorMismatches(mismatchRows, overlap: overlap, bandBudget: bandBudget)
                let candidate = Candidate(delta: delta, mismatches: mismatches, evidence: evidence)
                // A delta with too many mismatches between the edge bands can't win, but it still
                // counts as a rival: self-similar content (gradients, repeats) fits several deltas.
                contenders.append(candidate)
                guard interior <= max(interiorFloor, evidence / 8) else { return }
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
            // Nothing scrolled into place. "Not scrolled" needs nearly all detail rows unchanged.
            let unchanged = detailed - movingRows.count
            let changedAllowance = Int(Double(detailed) * config.maxChangedRowFractionForNoScroll)
            if unchanged >= minimumEvidence, movingRows.count <= changedAllowance { return .delta(0) }
            return blankFit || movingRows.count < minimumEvidence ? .ambiguous : .none
        }
    }

    /// Fewest mismatched rows left outside two edge bands (from the top and from the bottom of the
    /// overlap) whose combined height fits `bandBudget`. `rows` is sorted.
    static func interiorMismatches(_ rows: [Int], overlap: Int, bandBudget: Int) -> Int {
        var best = rows.count
        var bottomStart = 0
        // Top band holds rows[0..<top]; bottom band holds rows[bottomStart...].
        for top in 0...rows.count {
            let topSize = top == 0 ? 0 : rows[top - 1] + 1
            guard topSize <= bandBudget else { break }
            bottomStart = max(bottomStart, top)
            while bottomStart < rows.count, topSize + overlap - rows[bottomStart] > bandBudget { bottomStart += 1 }
            best = min(best, bottomStart - top)
        }
        return best
    }

    /// Rows at the top and bottom (each within a third of the frame) that are the same in both
    /// frames: sticky bars, for joining two frames that don't overlap.
    func unchangedEdgeRows(with current: ScrollRowSignatures) -> (top: Int, bottom: Int) {
        let zone = height / 3
        return withRowAccess(current) { rows in
            var top = 0
            while top < zone, rows.match(top, top) { top += 1 }
            var bottom = 0
            while bottom < zone, rows.match(height - 1 - bottom, height - 1 - bottom) { bottom += 1 }
            return (top, bottom)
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
                backgrounds.withUnsafeBufferPointer { bgA in
                    current.backgrounds.withUnsafeBufferPointer { bgB in
                        detailMasks.withUnsafeBufferPointer { maskA in
                            current.detailMasks.withUnsafeBufferPointer { maskB in
                                let a = a.baseAddress!, b = b.baseAddress!
                                let bgA = bgA.baseAddress!, bgB = bgB.baseAddress!
                                let maskA = maskA.baseAddress!, maskB = maskB.baseAddress!
                                let bucketCount = bucketCount
                                let threshold = threshold
                                let fraction = mismatchedBucketFraction
                                return body(RowAccess(
                                    match: { previousRow, currentRow in
                                        let ma = maskA[previousRow]
                                        let mb = maskB[currentRow]
                                        let sameBackground = abs(bgA[previousRow] - bgB[currentRow]) <= threshold
                                        // Flat rows: only the color matters.
                                        if ma | mb == 0 { return sameBackground }
                                        let allowed = Int(Double((ma | mb).nonzeroBitCount) * fraction)
                                        // Detail where the other row has background is a difference for sure.
                                        if sameBackground, (ma ^ mb).nonzeroBitCount > allowed { return false }
                                        let ra = a + previousRow * bucketCount
                                        let rb = b + currentRow * bucketCount
                                        var differing = 0
                                        var k = 0
                                        while k < bucketCount {
                                            if abs(ra[k] - rb[k]) > threshold {
                                                differing += 1
                                                if differing > allowed { return false }
                                            }
                                            k += 1
                                        }
                                        return true
                                    },
                                    informative: { maskB[$0] != 0 }
                                ))
                            }
                        }
                    }
                }
            }
        }
    }
}
