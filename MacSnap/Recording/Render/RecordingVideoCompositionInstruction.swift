import AVFoundation
import CoreMedia
import Foundation

/// Immutable `AVVideoCompositionInstructionProtocol` carrying a `RecordingRenderPlan` to `RecordingVideoCompositor`.
///
/// Safety invariant for `@unchecked Sendable`: all stored properties (`timeRange`, `sourceTrackID`,
/// `renderPlan`, and the `NSNumber` wrapper required by Obj-C `AVVideoCompositionInstructionProtocol`)
/// are immutable `let` values initialized once and read-only across compositor threads.
nonisolated final class RecordingVideoCompositionInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid
    let requiredSourceTrackIDs: [NSValue]?

    let sourceTrackID: CMPersistentTrackID
    let renderPlan: RecordingRenderPlan

    init(
        timeRange: CMTimeRange,
        sourceTrackID: CMPersistentTrackID,
        renderPlan: RecordingRenderPlan
    ) {
        self.timeRange = timeRange
        self.sourceTrackID = sourceTrackID
        self.requiredSourceTrackIDs = [NSNumber(value: sourceTrackID)]
        self.renderPlan = renderPlan
        super.init()
    }
}
