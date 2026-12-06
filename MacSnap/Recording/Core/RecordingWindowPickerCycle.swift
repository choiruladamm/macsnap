import CoreGraphics
import Foundation

/// Pure front-to-back window cycling helper for the recording window picker (Tab / Shift-Tab).
nonisolated enum RecordingWindowPickerCycle {
    static func nextWindowID(
        in orderedIDs: [CGWindowID],
        current: CGWindowID?,
        reverse: Bool
    ) -> CGWindowID? {
        guard !orderedIDs.isEmpty else { return nil }
        guard let current, let index = orderedIDs.firstIndex(of: current) else {
            return reverse ? orderedIDs.last : orderedIDs.first
        }
        let nextIndex = if reverse {
            (index - 1 + orderedIDs.count) % orderedIDs.count
        } else {
            (index + 1) % orderedIDs.count
        }
        return orderedIDs[nextIndex]
    }
}
