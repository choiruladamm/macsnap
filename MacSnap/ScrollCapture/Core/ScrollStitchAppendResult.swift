import Foundation

/// Outcome of `ScrollStitcher.append(frame:)`.
nonisolated enum ScrollStitchAppendResult: Equatable, Sendable {
    /// The frame was stitched; `newRows` rows of new content were added (the whole frame for the first one).
    case appended(newRows: Int)
    /// The frame shows the same content as the previous one (no scroll); nothing was added.
    case skippedNoScroll
    /// No overlap with the previous frame was found (scrolled too far, scrolled up, or content changed).
    /// Nothing was added; later frames are still matched against the last stitched frame.
    case noOverlap
    /// Adding the frame would pass `ScrollStitcherConfig.maxOutputHeight`. The stitcher stops appending.
    case heightLimitReached
    /// The frame's size differs from the first frame, or it could not be read.
    case invalidFrame
}
