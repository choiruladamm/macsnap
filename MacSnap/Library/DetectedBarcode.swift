import Foundation

/// A decoded barcode or QR code payload detected in a capture image.
nonisolated struct DetectedBarcode: Equatable, Hashable, Sendable {
    let payload: String
    let isQRCode: Bool

    /// Display-friendly single-line label, trimming web schemes for cleaner titles.
    var displayPayload: String {
        let trimmed = payload
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? payload.trimmingCharacters(in: .whitespacesAndNewlines)

        if let url = BarcodeReader.webURL(from: trimmed) {
            var formatted = trimmed
            if formatted.lowercased().hasPrefix("https://") {
                formatted = String(formatted.dropFirst("https://".count))
            } else if formatted.lowercased().hasPrefix("http://") {
                formatted = String(formatted.dropFirst("http://".count))
            }
            if url.path.isEmpty || url.path == "/", formatted.hasSuffix("/") {
                formatted.removeLast()
            }
            return formatted
        }
        return trimmed
    }
}
