import Foundation
import Observation

/// Horizontal range of the zoomed timeline content worth drawing: the visible viewport plus half a
/// viewport of overscan each side, snapped to `quantum` points. Only the tiled tracks observe it, and it
/// changes only when scrolling crosses a quantum boundary, so scrolling never re-renders the whole timeline.
@Observable
final class RecordingTimelineVisibleWindow {
    static let quantum = 256.0

    private(set) var minX = 0.0
    /// `0` until the first scroll geometry arrives; tracks then draw from the leading edge.
    private(set) var maxX = 0.0

    func update(offset: Double, viewportWidth: Double) {
        guard offset.isFinite, viewportWidth.isFinite, viewportWidth > 0 else { return }
        let overscan = viewportWidth * 0.5
        let newMinX = max(0, ((offset - overscan) / Self.quantum).rounded(.down) * Self.quantum)
        let newMaxX = ((offset + viewportWidth + overscan) / Self.quantum).rounded(.up) * Self.quantum
        if newMinX != minX { minX = newMinX }
        if newMaxX != maxX { maxX = newMaxX }
    }
}
