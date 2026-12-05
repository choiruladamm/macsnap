import Foundation
import Vision

enum TextRecognizer {
    static func text(inImageAt url: URL) async throws -> String {
        lines(in: try await request.perform(on: url))
    }

    static func text(inImageData data: Data) async throws -> String {
        lines(in: try await request.perform(on: data))
    }

    private static var request: RecognizeTextRequest {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        return request
    }

    private static func lines(in observations: [RecognizedTextObservation]) -> String {
        observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
