import CoreGraphics
import Foundation

/// Target output resolution policy for exported recordings.
nonisolated enum RecordingExportResolution: String, CaseIterable, Codable, Identifiable, Sendable {
    case source
    case p1080

    var id: String { rawValue }

    var title: String {
        switch self {
        case .source: "Source"
        case .p1080: "1080p"
        }
    }

    /// Computes even-rounded output pixel dimensions for `sourceSize` without upscaling.
    func outputSize(for sourceSize: CGSize) -> CGSize {
        let srcW = max(2.0, Double(sourceSize.width))
        let srcH = max(2.0, Double(sourceSize.height))

        let scaledW: Double
        let scaledH: Double
        switch self {
        case .source:
            scaledW = srcW
            scaledH = srcH
        case .p1080:
            let maxW = 1920.0
            let maxH = 1080.0
            let scale = min(1.0, min(maxW / srcW, maxH / srcH))
            scaledW = srcW * scale
            scaledH = srcH * scale
        }

        let evenW = max(2, Int(scaledW.rounded()) & ~1)
        let evenH = max(2, Int(scaledH.rounded()) & ~1)
        return CGSize(width: evenW, height: evenH)
    }
}
