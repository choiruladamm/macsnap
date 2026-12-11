import CoreGraphics
import Foundation

/// Output framing that crops the recording to a fixed aspect ratio (Social preset reframing).
nonisolated enum RecordingExportAspect: String, CaseIterable, Codable, Identifiable, Sendable {
    case wide16x9
    case square1x1

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wide16x9: "16:9"
        case .square1x1: "1:1"
        }
    }

    /// Default Social framing for a source: 16:9 for landscape, 1:1 for portrait and square sources
    /// (a 16:9 band cut from a portrait recording would lose most of it).
    static func socialDefault(for sourceSize: CGSize) -> RecordingExportAspect {
        let w = Double(sourceSize.width)
        let h = Double(sourceSize.height)
        return w.isFinite && h.isFinite && w > h ? .wide16x9 : .square1x1
    }

    /// Width divided by height.
    var ratio: Double {
        switch self {
        case .wide16x9: 16.0 / 9.0
        case .square1x1: 1.0
        }
    }
}
