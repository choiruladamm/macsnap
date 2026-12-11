import Foundation

/// Outcome of `ScrollStitcher.append(frame:)`. Only `.appended` changes the output.
nonisolated enum ScrollStitchAppendResult: Equatable, Sendable {
    /// The frame was stitched; `newRows` rows of new content were added (the whole frame for the first one).
    case appended(newRows: Int)
    /// The frame shows the same content as the previous one (no scroll); nothing was added.
    case skippedNoScroll
    /// The overlap can't be placed with confidence: it is blank, or repeating content fits several
    /// scroll positions equally well. Nothing was added; later frames are matched against the last
    /// stitched frame, so scrolling back to it resumes the capture.
    case ambiguousOverlap
    /// No overlap with the previous frame was found (scrolled too far, scrolled up, or content changed).
    /// Nothing was added; later frames are matched against the last stitched frame.
    case noOverlap
    /// Adding the frame would pass `ScrollStitcherConfig.maxOutputHeight`. The stitcher stops appending.
    case heightLimitReached
    /// The frame's size differs from the first frame, or it could not be read.
    case invalidFrame
}
