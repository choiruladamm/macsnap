import Foundation

/// Tuning for `ScrollStitcher`. The defaults suit Retina screen captures.
nonisolated struct ScrollStitcherConfig: Equatable, Sendable {
    /// Output height cap in pixels, sticky header and footer included.
    var maxOutputHeight: Int = 30_000
    /// Largest average per-channel difference (0...255) inside one column bucket for it to count as equal.
    var rowTolerance: Double = 2
    /// Share of a row's column buckets that may differ while the row still matches
    /// (an overlay scrollbar thumb or a caret only touches one or two buckets).
    var maxMismatchedBucketFraction: Double = 0.1
    /// Share of overlapping rows allowed to differ (sticky bars that appear or change, a blinking caret).
    var maxMismatchedRowFraction: Double = 0.35
    /// Fewest rows the previous and the new frame must share before a match is trusted.
    var minimumOverlapRows: Int = 24
    /// Fewest matched rows with visible detail (not a flat color) a match needs. Blank overlaps carry no evidence.
    var minimumEvidenceRows: Int = 8
    /// Two candidate scroll deltas further apart than this that score about the same make the match ambiguous.
    var ambiguityRadiusRows: Int = 4

    static let `default` = ScrollStitcherConfig()
}
