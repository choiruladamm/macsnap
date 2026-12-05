import CoreGraphics
import Foundation

/// Result metadata returned after a successful auto-zoom recording export.
nonisolated struct RecordingExportResult: Equatable, Sendable {
    let outputURL: URL
    let outputSize: CGSize
    let duration: Double
    let segmentCount: Int
}
