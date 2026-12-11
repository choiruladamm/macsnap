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
    /// (didn't stay put between the frames), so sticky bars can't vote for "no scroll".
    ///
    /// Only deltas inside `window` (the expected scroll, when the caller knows it) are tried. A delta
    /// *passes* when it has enough evidence and its mismatched rows are explained: bands touching the top
    /// or bottom edge (sticky or appearing bars), parts of the screen that stayed put (a fixed sidebar),
    /// up to two contiguous runs in between (a hover highlight, a progress bar), and a few scattered
    /// rows. The cleanest passing delta wins; another far-apart one about as clean makes the overlap
    /// `.ambiguous`, since repeating content (forms, calendars, grids) fits a delta one period off as
    /// well as the true one. `startAt` (usually the last delta) is tried first.
    func overlap(
        with current: ScrollRowSignatures, top: Int, bottom: Int, window: ClosedRange<Int>?, startAt: Int?,
        config: ScrollStitcherConfig
    ) -> Overlap {
        let count = bottom - top
        let minimumOverlap = config.minimumOverlap(frameHeight: height)
        let minimumEvidence = config.minimumEvidence(frameHeight: height)
        guard count >= minimumOverlap else { return .none }
        let maxDelta = count - minimumOverlap
        let runLimit = max(1, Int(Double(height) * config.maxInteriorMismatchRunFraction))
        let hinted = window != nil
        // With an expected window that lies wholly within reach, the true delta is always among the
        // candidates, so changed content is tolerated (a caret, relabeled "N min ago" rows) and the
        // cleanest delta wins; a rival only matters if it is about as clean. Otherwise (no window, or the
        // window reaches past the smallest overlap allowed) a match must prove itself strictly: runs
        // between the edge bands must be wide (a highlight, a bar) and only a few rows may scatter,
        // since a delta one repeat off differs from the truth only by a changed title or timestamp.
        let lenient = window.map { $0.upperBound <= maxDelta } ?? false

        struct Candidate {
            let delta: Int
            let mismatches: Int
            let evidence: Int
            let passes: Bool
            /// Mismatched rows nothing explains (no bar, band or run).
            let scattered: Int
            /// Mean bucket difference over the rows that matched: about 0 at the true delta of a still
            /// page, larger at a neighbor on smooth content (a gradient matches within tolerance).
            var residual: Float = 0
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

            var candidates: [Candidate] = []
            var mismatchRows: [Int] = []
            var wideRows: [Bool] = []
            /// Some delta lines up without contradiction but has too little detail to prove it.
            var blankFit = false
            /// Some delta fails only the stricter no-window rules: the content moved, so it isn't "not scrolled".
            var looseFit = false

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

                let bandBudget = Int(Double(overlap) * config.maxMismatchedRowFraction)
                let scatterFloor = max(2, Int(Double(overlap) * config.maxInteriorMismatchedRowFraction))
                // No score pruning: a smaller overlap that passes must still be seen, as a rival.
                // In a checkable window, changing regions (a video, a floating player) may be large.
                let mismatchLimit = lenient
                    ? bandBudget + config.maxInteriorMismatchRuns * height / 2 + max(scatterFloor, available / 4)
                    : bandBudget + config.maxInteriorMismatchRuns * runLimit + scatterFloor
                var mismatches = 0
                var movedMismatches = 0
                var evidence = 0
                mismatchRows.removeAll(keepingCapacity: true)
                wideRows.removeAll(keepingCapacity: true)
                for i in 0..<overlap {
                    if rows.match(top + delta + i, top + i) {
                        if moving[i] { evidence += 1 }
                    } else {
                        mismatches += 1
                        mismatchRows.append(i)
                        // Explained: a row (or the part of it that differs, e.g. a fixed sidebar) that
                        // stayed put on screen, or a bar or tint across the row.
                        let still = !moving[i] || rows.differsOnlyWhereStill(top + delta + i, top + i)
                        if !still { movedMismatches += 1 }
                        wideRows.append(still || rows.wide(top + delta + i, top + i))
                        if mismatches > mismatchLimit { return }
                    }
                }
                // Rows nothing explains: decides between candidates, and whether a strict match passes.
                let scattered = Self.scatteredMismatches(
                    mismatchRows, explained: wideRows, narrowRuns: lenient, overlap: overlap, bandBudget: bandBudget,
                    runs: config.maxInteriorMismatchRuns, runLimit: runLimit
                )
                // Loose count: edge bands are free and runs may be narrow (a caret, a changing block).
                func looseScattered(runLimit: Int) -> Int {
                    Self.scatteredMismatches(
                        mismatchRows, explained: nil, narrowRuns: true, overlap: overlap, bandBudget: bandBudget,
                        runs: config.maxInteriorMismatchRuns, runLimit: runLimit
                    )
                }
                guard evidence >= minimumEvidence else {
                    if scattered <= scatterFloor { blankFit = true }
                    return
                }
                // Rows that stayed put (sticky bars) never count toward the overlap. Strictly, content
                // that moved but doesn't line up may be at most half the evidence; loosely, twice it.
                let passes: Bool
                if lenient {
                    passes = looseScattered(runLimit: height / 2) <= max(scatterFloor, evidence / 4)
                        && movedMismatches <= evidence * 2
                        && overlap - (mismatches - movedMismatches) >= minimumOverlap
                } else {
                    passes = scattered <= scatterFloor
                        && movedMismatches * 2 <= evidence
                        && overlap - (mismatches - movedMismatches) >= minimumOverlap
                        && (hinted || Double(evidence) >= Double(minimumEvidence) * config.unhintedEvidenceFactor)
                }
                var candidate = Candidate(
                    delta: delta, mismatches: mismatches, evidence: evidence, passes: passes, scattered: scattered
                )
                if !passes, !hinted, !looseFit {
                    looseFit = looseScattered(runLimit: runLimit) <= max(scatterFloor, evidence / 8)
                }
                if candidate.passes {
                    var total: Float = 0
                    var matched = 0
                    for i in 0..<overlap where rows.match(top + delta + i, top + i) {
                        total += rows.difference(top + delta + i, top + i)
                        matched += 1
                    }
                    candidate.residual = total / Float(max(1, matched))
                }
                candidates.append(candidate)
            }

            let low = max(1, window?.lowerBound ?? 1)
            let high = min(maxDelta, window?.upperBound ?? maxDelta)
            if low <= high {
                if let startAt, (low...high).contains(startAt) { evaluate(startAt) }
                // ponytail: every delta gets the coarse pass; fine for screen-sized frames,
                // add a downsampled-rows pass first if very tall frames get slow.
                for delta in low...high where delta != startAt { evaluate(delta) }
            }

            let passing = candidates.filter(\.passes).sorted { $0.delta < $1.delta }
            if let best = passing.min(by: {
                ($0.scattered, $0.residual, -$0.score) < ($1.scattered, $1.residual, -$1.score)
            }) {
                // The cleanest delta wins: fewest unexplained rows, then closest fit. Smooth content
                // (gradients) passes on a contiguous run of deltas around the true one: there the closest
                // fit must clearly beat the far members of the run. A passing delta outside the run that
                // is about as clean means the content repeats; so does a near-tie that only failed
                // between the edge bands (self-similar content). Either way, don't guess.
                let cleanMargin = max(4, best.scattered / 4)
                var islandLow = best.delta
                var islandHigh = best.delta
                for candidate in passing where candidate.delta > best.delta {
                    guard candidate.delta - islandHigh <= config.ambiguityRadiusRows else { break }
                    islandHigh = candidate.delta
                }
                for candidate in passing.reversed() where candidate.delta < best.delta {
                    guard islandLow - candidate.delta <= config.ambiguityRadiusRows else { break }
                    islandLow = candidate.delta
                }
                let rivalled = candidates.contains { candidate in
                    guard abs(candidate.delta - best.delta) > config.ambiguityRadiusRows else { return false }
                    guard candidate.passes else { return candidate.score >= best.score - best.margin }
                    guard candidate.scattered <= best.scattered + cleanMargin else { return false }
                    if (islandLow...islandHigh).contains(candidate.delta) {
                        return candidate.residual <= best.residual * 2 + 0.01
                    }
                    return true
                }
                return rivalled ? .ambiguous : .delta(best.delta)
            }
            if looseFit { return .ambiguous }
            // Nothing scrolled into place. "Not scrolled" needs nearly all detail rows unchanged.
            let unchanged = detailed - movingRows.count
            let changedAllowance = Int(Double(detailed) * config.maxChangedRowFractionForNoScroll)
            if unchanged >= minimumEvidence, movingRows.count <= changedAllowance { return .delta(0) }
            return blankFit || movingRows.count < minimumEvidence ? .ambiguous : .none
        }
    }

    /// Mismatched rows left over once two edge bands (from the top and the bottom of the overlap, together
    /// at most `bandBudget` rows) and up to `runs` contiguous runs of at most `runLimit` rows in between
    /// are set aside. `rows` is sorted. The bands are the pair leaving the fewest rows in between.
    /// With `explained` given, only rows that differ across most of the width or stayed put (bars,
    /// tints, sticky rows) may sit in a band: a changed title or a calendar event changes only part of
    /// a row and moves. Unless `narrowRuns`, a run also counts only when most of its rows are such rows.
    static func scatteredMismatches(
        _ rows: [Int], explained: [Bool]?, narrowRuns: Bool, overlap: Int, bandBudget: Int, runs: Int, runLimit: Int
    ) -> Int {
        var bestTop = 0
        var bestBottom = rows.count
        var bottomStart = 0
        // Top band holds rows[0..<top]; bottom band holds rows[bottomStart...].
        for top in 0...rows.count {
            let topSize = top == 0 ? 0 : rows[top - 1] + 1
            guard topSize <= bandBudget else { break }
            bottomStart = max(bottomStart, top)
            while bottomStart < rows.count, topSize + overlap - rows[bottomStart] > bandBudget { bottomStart += 1 }
            if bottomStart - top < bestBottom - bestTop {
                bestTop = top
                bestBottom = bottomStart
            }
        }
        // A bar is one block reaching the edge: if most of its rows are explained, so is the rest (its
        // label rows may differ only in part).
        var forgiven = Set<Int>()
        if let explained {
            func forgiveBlock(_ indices: [Int], edgeRow: Int) {
                var block: [Int] = []
                var last = edgeRow
                for index in indices {
                    guard abs(rows[index] - last) <= 5 else { break }
                    block.append(index)
                    last = rows[index]
                }
                if block.filter({ explained[$0] }).count * 5 >= block.count * 4 { forgiven.formUnion(block) }
            }
            forgiveBlock(Array(0..<bestTop), edgeRow: 0)
            forgiveBlock(Array((bestBottom..<rows.count).reversed()), edgeRow: overlap - 1)
        }
        // Rows still to explain: everything between the bands, plus band rows that a bar doesn't explain.
        var leftover: [Int] = []
        for index in rows.indices
        where (bestTop..<bestBottom).contains(index) || (explained?[index] == false && !forgiven.contains(index)) {
            leftover.append(index)
        }
        guard let first = leftover.first else { return 0 }
        // Contiguous runs (gaps of up to 4 rows bridged): rows spanned, rows in the run, explained rows.
        var freeable: [Int] = []
        var runStart = rows[first]
        var runEnd = rows[first]
        var runCount = 0
        var runExplained = 0
        func closeRun() {
            if runEnd - runStart + 1 <= runLimit, runExplained * 5 >= runCount * 4 { freeable.append(runCount) }
        }
        for index in leftover {
            let row = rows[index]
            if runCount > 0, row - runEnd > 5 {
                closeRun()
                runStart = row
                runCount = 0
                runExplained = 0
            }
            runEnd = row
            runCount += 1
            if narrowRuns || explained?[index] ?? true { runExplained += 1 }
        }
        closeRun()
        return leftover.count - freeable.sorted(by: >).prefix(runs).reduce(0, +)
    }

    /// Sticky rows once `delta` is known: rows near the top / bottom of the overlap that don't follow
    /// the scroll and reach the edge (gaps of matching rows up to `bridgedGap` are bridged, for padding
    /// inside a bar). A changed row further in (a caret, a highlight) isn't a bar.
    func stickyRows(with current: ScrollRowSignatures, delta: Int) -> (header: Int, footer: Int) {
        let overlap = height - delta
        let zone = min(height / 3, overlap / 2)
        let bridgedGap = max(24, height / 40)
        return withRowAccess(current) { rows in
            var header = 0
            var footer = 0
            for i in 0..<zone where !rows.match(delta + i, i) {
                if i - header <= bridgedGap { header = i + 1 }
            }
            for i in 0..<zone where !rows.match(height - 1 - i, overlap - 1 - i) {
                if i - footer <= bridgedGap { footer = i + 1 }
            }
            return (header, footer)
        }
    }

    /// Pointer-based row access, so the hot comparison loop skips per-call array overhead.
    private struct RowAccess {
        let match: (_ previousRow: Int, _ currentRow: Int) -> Bool
        let informative: (_ currentRow: Int) -> Bool
        /// Every bucket where the rows differ shows the same in the previous frame's row at the current
        /// row's screen position: the difference is a still part of the screen (a fixed sidebar).
        let differsOnlyWhereStill: (_ previousRow: Int, _ currentRow: Int) -> Bool
        /// Mean absolute bucket difference.
        let difference: (_ previousRow: Int, _ currentRow: Int) -> Float
        /// At least three quarters of the buckets differ (a tint or bar across the row).
        let wide: (_ previousRow: Int, _ currentRow: Int) -> Bool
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
                                    informative: { maskB[$0] != 0 },
                                    differsOnlyWhereStill: { previousRow, currentRow in
                                        let ra = a + previousRow * bucketCount
                                        let rb = b + currentRow * bucketCount
                                        let still = a + currentRow * bucketCount
                                        var k = 0
                                        while k < bucketCount {
                                            if abs(ra[k] - rb[k]) > threshold, abs(still[k] - rb[k]) > threshold { return false }
                                            k += 1
                                        }
                                        return true
                                    },
                                    difference: { previousRow, currentRow in
                                        let ra = a + previousRow * bucketCount
                                        let rb = b + currentRow * bucketCount
                                        var total: Float = 0
                                        var k = 0
                                        while k < bucketCount {
                                            total += abs(ra[k] - rb[k])
                                            k += 1
                                        }
                                        return total / Float(bucketCount)
                                    },
                                    wide: { previousRow, currentRow in
                                        let ra = a + previousRow * bucketCount
                                        let rb = b + currentRow * bucketCount
                                        var differing = 0
                                        var k = 0
                                        while k < bucketCount {
                                            if abs(ra[k] - rb[k]) > threshold { differing += 1 }
                                            k += 1
                                        }
                                        return differing * 4 >= bucketCount * 3
                                    }
                                ))
                            }
                        }
                    }
                }
            }
        }
    }
}
