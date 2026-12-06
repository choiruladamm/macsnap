import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation

/// Generates evenly-spaced timeline filmstrip thumbnails off the main actor.
nonisolated enum RecordingTimelineThumbnails {
    @concurrent
    static func generate(
        for url: URL,
        duration: Double,
        count: Int = 14,
        maxPixelSize: CGSize = CGSize(width: 220, height: 132)
    ) async -> [CGImage] {
        guard duration.isFinite, duration > 0, count > 0 else { return [] }

        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = maxPixelSize
        let tolerance = CMTime(seconds: min(0.15, duration / Double(max(count * 2, 1))), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        var images: [CGImage] = []
        images.reserveCapacity(count)

        for index in 0..<count {
            if Task.isCancelled { return [] }
            let fraction = (Double(index) + 0.5) / Double(count)
            let seconds = min(max(fraction * duration, 0.0), max(0.0, duration - 0.01))
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            if let cgImage = try? await generator.image(at: time).image {
                images.append(cgImage)
            }
        }

        return images
    }
}
