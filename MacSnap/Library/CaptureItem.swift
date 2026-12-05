import Foundation

/// A single captured PNG in the save folder along with any sidecar OCR text.
nonisolated struct CaptureItem: Identifiable, Equatable, Hashable, Sendable {
    let url: URL
    let fileName: String
    let modificationDate: Date
    let ocrText: String
    let hasOCRSidecar: Bool

    var id: URL { url }

    /// Stable cache identifier that invalidates if the file at `url` is overwritten.
    var cacheKey: String {
        "\(url.path)|\(modificationDate.timeIntervalSinceReferenceDate)"
    }

    func matches(_ query: String) -> Bool {
        fileName.localizedStandardContains(query) || ocrText.localizedStandardContains(query)
    }
}
