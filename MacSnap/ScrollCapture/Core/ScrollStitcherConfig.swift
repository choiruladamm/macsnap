import Foundation

/// Tuning for `ScrollStitcher`. The defaults suit Retina screen captures.
nonisolated struct ScrollStitcherConfig: Equatable, Sendable {
    /// Output height cap in pixels, sticky header and footer included.
    var maxOutputHeight: Int = 30_000
    /// Largest average per-channel difference (0...255) inside one column bucket for two rows to count as equal.
    var rowTolerance: Double = 2
    /// Share of overlapping rows allowed to differ (a blinking caret, a hover highlight).
    var maxMismatchedRowFraction: Double = 0.02
    /// Fewest rows the previous and the new frame must share before a match is trusted.
    var minimumOverlapRows: Int = 24

    static let `default` = ScrollStitcherConfig()
}
