import Foundation

/// Tuning for `ScrollStitcher`. The defaults suit Retina screen captures.
nonisolated struct ScrollStitcherConfig: Equatable, Sendable {
    /// Output height cap in pixels, sticky header and footer included.
    var maxOutputHeight: Int = 30_000
    /// Largest average per-channel difference (0...255) inside one column bucket for it to count as equal.
    var rowTolerance: Double = 2
    /// Right-hand share of the frame left out of matching: the macOS overlay scrollbar lives there.
    var ignoredTrailingWidthFraction: Double = 0.02
    /// Share of a row pair's detail buckets (buckets that aren't background in either row) that may
    /// differ while the rows still match, e.g. a caret next to text. Background never counts, so two
    /// short labels that differ never match just because the rest of the row is blank.
    var maxMismatchedBucketFraction: Double = 0.1
    /// Share of overlapping rows allowed to differ (sticky bars that appear or change, a blinking caret).
    var maxMismatchedRowFraction: Double = 0.35
    /// Share of detail rows that may change while a frame still counts as "not scrolled".
    var maxChangedRowFractionForNoScroll: Double = 0.1
    /// Fewest rows the previous and the new frame must share, as rows and as a share of the frame height.
    var minimumOverlapRows: Int = 24
    var minimumOverlapFraction: Double = 0.125
    /// Fewest matched detail rows (not flat color) a match needs, as rows and as a share of the frame height.
    var minimumEvidenceRows: Int = 8
    var minimumEvidenceFraction: Double = 1.0 / 60
    /// Two candidate scroll deltas further apart than this that score about the same make the match ambiguous.
    var ambiguityRadiusRows: Int = 4

    static let `default` = ScrollStitcherConfig()

    func minimumOverlap(frameHeight: Int) -> Int {
        max(1, minimumOverlapRows, Int(Double(frameHeight) * minimumOverlapFraction))
    }

    func minimumEvidence(frameHeight: Int) -> Int {
        max(1, minimumEvidenceRows, Int(Double(frameHeight) * minimumEvidenceFraction))
    }
}
