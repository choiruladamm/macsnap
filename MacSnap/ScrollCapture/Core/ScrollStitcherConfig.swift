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
    /// Between those edge bands, up to this many contiguous runs of mismatched rows are allowed, each at
    /// most this share of the frame height: a hover highlight or a progress bar that stays on screen
    /// differs where it was in the previous frame and where it is now.
    var maxInteriorMismatchRuns: Int = 2
    var maxInteriorMismatchRunFraction: Double = 0.125
    /// Share of overlapping rows outside those bands and runs that may still differ (at least 2): kept
    /// small, since a delta one repeat off (a form section, a calendar month) differs from the true one
    /// only by a changed title or timestamp.
    var maxInteriorMismatchedRowFraction: Double = 0.005
    /// Share of detail rows that may change while a frame still counts as "not scrolled".
    var maxChangedRowFractionForNoScroll: Double = 0.1
    /// Fewest rows the previous and the new frame must share, as rows and as a share of the frame height.
    var minimumOverlapRows: Int = 24
    var minimumOverlapFraction: Double = 0.125
    /// Fewest matched detail rows (not flat color) a match needs, as rows and as a share of the frame height.
    var minimumEvidenceRows: Int = 8
    var minimumEvidenceFraction: Double = 1.0 / 60
    /// Without an expected delta, a match needs this many times the minimum evidence: repeating grids
    /// (calendars, spreadsheets) look unmoved on most rows, leaving little real evidence.
    var unhintedEvidenceFactor: Double = 1.5
    /// Two candidate scroll deltas further apart than this that score about the same make the match ambiguous.
    var ambiguityRadiusRows: Int = 4
    /// Mean bucket difference (0–255) over matched rows below which a fit counts as exact.
    var exactFitResidual: Float = 0.01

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
