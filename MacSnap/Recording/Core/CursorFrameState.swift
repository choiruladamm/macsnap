import Foundation

/// Evaluated cursor rendering state at a specific video timestamp.
nonisolated struct CursorFrameState: Equatable, Sendable {
    nonisolated struct Ripple: Equatable, Sendable {
        let position: ZoomFocusPoint
        let progress: Double
        let button: RecordingEventLog.MouseButton
    }

    let position: ZoomFocusPoint
    /// Cursor pointer opacity in `[0, 1]` (0 when outside frame or faded out while idle).
    let opacity: Double
    /// Subtle scale bounce while mouse button is pressed (`0.86...1.0`).
    let pressScale: Double
    /// Active click ripples whose animation overlaps the evaluated timestamp.
    let ripples: [Ripple]

    static let hidden = CursorFrameState(
        position: .center,
        opacity: 0.0,
        pressScale: 1.0,
        ripples: []
    )
}
