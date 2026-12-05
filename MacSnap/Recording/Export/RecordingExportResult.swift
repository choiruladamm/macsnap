import CoreGraphics
import Foundation

/// Result metadata returned after a successful recording export (MP4 or GIF).
nonisolated struct RecordingExportResult: Equatable, Sendable {
    let outputURL: URL
    let outputSize: CGSize
    let duration: Double
    let segmentCount: Int
    let frameCount: Int?
    let warning: String?

    init(
        outputURL: URL,
        outputSize: CGSize,
        duration: Double,
        segmentCount: Int,
        frameCount: Int? = nil,
        warning: String? = nil
    ) {
        self.outputURL = outputURL
        self.outputSize = outputSize
        self.duration = duration
        self.segmentCount = segmentCount
        self.frameCount = frameCount
        self.warning = warning
    }
}
