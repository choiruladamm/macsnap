import CoreGraphics
import Foundation

/// Result metadata returned after a successful auto-zoom recording export.
nonisolated struct RecordingExportResult: Equatable, Sendable {
    let outputURL: URL
    let outputSize: CGSize
    let duration: Double
    let segmentCount: Int
    let warning: String?

    init(
        outputURL: URL,
        outputSize: CGSize,
        duration: Double,
        segmentCount: Int,
        warning: String? = nil
    ) {
        self.outputURL = outputURL
        self.outputSize = outputSize
        self.duration = duration
        self.segmentCount = segmentCount
        self.warning = warning
    }
}
