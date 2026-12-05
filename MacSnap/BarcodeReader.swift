import Foundation
import Vision

nonisolated enum BarcodeReader {
    static func detect(inImageAt url: URL) async throws -> DetectedBarcode? {
        firstBarcode(in: try await DetectBarcodesRequest().perform(on: url))
    }

    static func payload(inImageAt url: URL) async throws -> String? {
        try await detect(inImageAt: url)?.payload
    }

    static func payload(inImageData data: Data) async throws -> String? {
        firstBarcode(in: try await DetectBarcodesRequest().perform(on: data))?.payload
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

    private static func firstBarcode(in observations: [BarcodeObservation]) -> DetectedBarcode? {
        guard let match = observations.first(where: { $0.payloadString?.isEmpty == false }),
              let payload = match.payloadString else {
            return nil
        }
        return DetectedBarcode(payload: payload, isQRCode: match.symbology == .qr)
    }
}
