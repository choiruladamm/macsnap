import CoreGraphics
import Foundation

/// Lightweight, testable value representation of an `SCWindow` for capture-filter decisions.
nonisolated struct RecordingCaptureWindowDescriptor: Equatable, Sendable {
    let windowID: CGWindowID
    let ownerProcessID: pid_t?
    let ownerBundleIdentifier: String?
    let windowLayer: Int
    let title: String?
}
