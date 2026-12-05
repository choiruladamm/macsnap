import Foundation

/// A single captured PNG in the save folder along with its metadata, OCR sidecar text, and barcode payload.
nonisolated struct CaptureItem: Identifiable, Equatable, Hashable, Sendable {
    let url: URL
    let standardizedURL: URL
    let fileName: String
    let modificationDate: Date
    let pixelWidth: Int?
    let pixelHeight: Int?
    let ocrText: String
    let hasOCRSidecar: Bool
    let windowName: String?
    let barcode: DetectedBarcode?

    init(
        url: URL,
        fileName: String,
        modificationDate: Date,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        ocrText: String,
        hasOCRSidecar: Bool,
        windowName: String? = nil,
        barcode: DetectedBarcode? = nil
    ) {
        self.url = url
        self.standardizedURL = url.standardizedFileURL
        self.fileName = fileName
        self.modificationDate = modificationDate
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.ocrText = ocrText
        self.hasOCRSidecar = hasOCRSidecar
        self.windowName = windowName
        self.barcode = barcode
    }

    var id: URL { url }

    /// Stable cache identifier that invalidates if the file at `url` is overwritten.
    var cacheKey: String {
        "\(url.path)|\(modificationDate.timeIntervalSinceReferenceDate)"
    }

    var hasBarcode: Bool {
        barcode != nil
    }

    var kind: CaptureKind {
        if let barcode {
            barcode.isQRCode ? .qrCode : .barcode
        } else if hasOCRSidecar {
            .text
        } else {
            .image
        }
    }

    /// Useful display title derived from OCR text, QR/barcode payload, window name, or time—never the raw filename.
    var displayTitle: String {
        if let firstOCRLine {
            return firstOCRLine
        }
        if let barcode, !barcode.displayPayload.isEmpty {
            return barcode.displayPayload
        }
        if let windowName, !windowName.isEmpty {
            return windowName
        }
        return modificationDate.formatted(date: .omitted, time: .standard)
    }

    var timeText: String {
        modificationDate.formatted(date: .omitted, time: .shortened)
    }

    var pixelSizeText: String? {
        guard let pixelWidth, let pixelHeight, pixelWidth > 0, pixelHeight > 0 else {
            return nil
        }
        return "\(pixelWidth)×\(pixelHeight)"
    }

    var subtitleText: String {
        if let pixelSizeText {
            "\(timeText) · \(pixelSizeText)"
        } else {
            timeText
        }
    }

    func matches(_ query: String) -> Bool {
        displayTitle.localizedStandardContains(query)
            || ocrText.localizedStandardContains(query)
            || (barcode?.payload.localizedStandardContains(query) ?? false)
            || (windowName?.localizedStandardContains(query) ?? false)
            || fileName.localizedStandardContains(query)
    }

    func withBarcode(_ barcode: DetectedBarcode?) -> CaptureItem {
        CaptureItem(
            url: url,
            fileName: fileName,
            modificationDate: modificationDate,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            ocrText: ocrText,
            hasOCRSidecar: hasOCRSidecar,
            windowName: windowName,
            barcode: barcode
        )
    }

    private var firstOCRLine: String? {
        ocrText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }
}
