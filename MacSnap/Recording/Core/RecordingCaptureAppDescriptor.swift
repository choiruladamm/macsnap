import Foundation

/// Lightweight, testable value representation of an `SCRunningApplication`.
nonisolated struct RecordingCaptureAppDescriptor: Equatable, Sendable {
    let processID: pid_t
    let bundleIdentifier: String
}
