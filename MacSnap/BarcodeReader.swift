import Foundation
import Vision

nonisolated enum BarcodeReader {
    static func payload(inImageAt url: URL) async throws -> String? {
        firstPayload(in: try await DetectBarcodesRequest().perform(on: url))
    }

    static func payload(inImageData data: Data) async throws -> String? {
        firstPayload(in: try await DetectBarcodesRequest().perform(on: data))
    }

    /// Returns an `http` or `https` URL when the payload is a valid web address.
    static func webURL(from payload: String) -> URL? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            let url = URL(string: trimmed, encodingInvalidCharacters: false),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = url.host(), !host.isEmpty
        else {
            return nil
        }
        return url
    }

    private static func firstPayload(in observations: [BarcodeObservation]) -> String? {
        observations.compactMap(\.payloadString).first { !$0.isEmpty }
    }
}
