import Foundation

/// Tuning for `ScrollStitcher`. The defaults suit Retina screen captures.
nonisolated struct ScrollStitcherConfig: Equatable, Sendable {
    /// Output height cap in pixels, sticky header and footer included.
    var maxOutputHeight: Int = 30_000
    /// Largest average per-channel difference (0...255) inside one column bucket for it to count as equal.
    var rowTolerance: Double = 2
    /// Right-hand strip left out of matching, as a share of the width and at least this many pixels:
    /// macOS scrollbars live there (overlay thumbs, and 15 pt legacy tracks = 30 px at 2x).
    var ignoredTrailingWidthFraction: Double = 0.02
    var ignoredTrailingMinimumPixels: Int = 32
    /// Share of a row pair's detail buckets (buckets that aren't background in either row) that may
    /// differ while the rows still match, e.g. a caret next to text. Background never counts, so two
    /// short labels that differ never match just because the rest of the row is blank.
    var maxMismatchedBucketFraction: Double = 0.1
    /// Share of overlapping rows that may differ inside bands touching the top or bottom edge of the
    /// overlap (sticky or overlay bars that appear or change).
    var maxMismatchedRowFraction: Double = 0.45
    /// Share of overlapping rows between those bands that may differ (a caret, a hover highlight).
    /// A match with plenty of evidence may also have one interior mismatch per eight matched detail rows.
    var maxInteriorMismatchedRowFraction: Double = 0.02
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

    func ignoredTrailingWidth(frameWidth: Int) -> Int {
        min(frameWidth / 4, max(ignoredTrailingMinimumPixels, Int(Double(frameWidth) * ignoredTrailingWidthFraction)))
    }

    func minimumOverlap(frameHeight: Int) -> Int {
        max(1, minimumOverlapRows, Int(Double(frameHeight) * minimumOverlapFraction))
    }

    func minimumEvidence(frameHeight: Int) -> Int {
        max(1, minimumEvidenceRows, Int(Double(frameHeight) * minimumEvidenceFraction))
    }
}
