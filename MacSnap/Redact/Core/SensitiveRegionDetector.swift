import CoreGraphics
import Vision

/// Finds sensitive text in an image: Vision OCR, then `SensitiveTextRules` per recognised line.
/// Runs off the main actor, keeps nothing after it returns, and never logs or writes the text.
nonisolated enum SensitiveRegionDetector {
    /// Returns one region per matched substring (character-range box, not the whole line).
    /// Throws `CancellationError` when the calling task is cancelled.
    @concurrent
    static func regions(in image: CGImage) async throws -> [SensitiveRegion] {
        try Task.checkCancellation()
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Correction rewrites tokens toward dictionary words, which breaks keys and IBANs.
        request.usesLanguageCorrection = false
        let observations = try await request.perform(on: image)
        try Task.checkCancellation()

        let imageSize = CGSize(width: image.width, height: image.height)
        var regions: [SensitiveRegion] = []
        for observation in observations {
            guard let candidate = observation.topCandidates(1).first else { continue }
            for match in SensitiveTextRules.matches(in: candidate.string) {
                guard let box = candidate.boundingBox(for: match.range) else { continue }
                let rect = box.boundingBox.toImageCoordinates(imageSize, origin: .upperLeft)
                regions.append(SensitiveRegion(kind: match.kind, rect: rect.integral))
            }
        }
        return regions
    }
}
