import Foundation

/// A single captured screenshot or screen recording in the save folder along with its metadata and sidecars.
nonisolated struct CaptureItem: Identifiable, Equatable, Hashable, Sendable {
    let url: URL
    let standardizedURL: URL
    let fileName: String
    let modificationDate: Date
    let fileSize: Int64
    let pixelWidth: Int?
    let pixelHeight: Int?
    let isVideo: Bool
    let duration: TimeInterval?
    let hasEventLog: Bool
    let ocrText: String
    let hasOCRSidecar: Bool
    let windowName: String?
    let barcode: DetectedBarcode?
    let tags: [String]

    init(
        url: URL,
        fileName: String,
        modificationDate: Date,
        fileSize: Int64 = 0,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        isVideo: Bool? = nil,
        duration: TimeInterval? = nil,
        hasEventLog: Bool = false,
        ocrText: String,
        hasOCRSidecar: Bool,
        windowName: String? = nil,
        barcode: DetectedBarcode? = nil,
        tags: [String] = []
    ) {
        self.url = url
        self.standardizedURL = url.standardizedFileURL
        self.fileName = fileName
        self.modificationDate = modificationDate
        self.fileSize = fileSize
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.isVideo = isVideo ?? RecordingFileNaming.isRecordingFile(url)
        self.duration = duration
        self.hasEventLog = hasEventLog
        self.ocrText = ocrText
        self.hasOCRSidecar = hasOCRSidecar
        self.windowName = windowName
        self.barcode = barcode
        self.tags = tags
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
        if isVideo {
            .recording
        } else if let barcode {
            barcode.isQRCode ? .qrCode : .barcode
        } else if hasOCRSidecar {
            .text
        } else {
            .image
        }
    }

    /// Useful display title: a custom user-given filename if renamed, otherwise OCR text, QR/barcode payload, window name, or time.
    var displayTitle: String {
        if let customTitle {
            return customTitle
        }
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

    var fileNameStem: String {
        url.deletingPathExtension().lastPathComponent
    }

    var fileSizeText: String {
        fileSize.formatted(.byteCount(style: .file))
    }

    var timeText: String {
        modificationDate.formatted(date: .omitted, time: .shortened)
    }

    var durationText: String? {
        guard isVideo, let duration, duration.isFinite, duration >= 0 else {
            return nil
        }
        let roundedSeconds = Int(duration.rounded())
        if roundedSeconds >= 3600 {
            return Duration.seconds(roundedSeconds).formatted(.time(pattern: .hourMinuteSecond))
        }
        return Duration.seconds(roundedSeconds).formatted(.time(pattern: .minuteSecond))
    }

    var pixelSizeText: String? {
        guard let pixelWidth, let pixelHeight, pixelWidth > 0, pixelHeight > 0 else {
            return nil
        }
        return "\(pixelWidth)×\(pixelHeight)"
    }

    var subtitleText: String {
        if let durationText, let pixelSizeText {
            "\(durationText) · \(pixelSizeText)"
        } else if let durationText {
            "\(timeText) · \(durationText)"
        } else if let pixelSizeText {
            "\(timeText) · \(pixelSizeText)"
        } else {
            timeText
        }
    }

    func subtitleText(showingFileSize: Bool) -> String {
        if showingFileSize {
            if let durationText {
                "\(fileSizeText) · \(durationText)"
            } else {
                "\(fileSizeText) · \(timeText)"
            }
        } else {
            subtitleText
        }
    }

    func matches(_ query: String) -> Bool {
        displayTitle.localizedStandardContains(query)
            || ocrText.localizedStandardContains(query)
            || (barcode?.payload.localizedStandardContains(query) ?? false)
            || (windowName?.localizedStandardContains(query) ?? false)
            || fileName.localizedStandardContains(query)
            || tags.contains { $0.localizedStandardContains(query) }
    }

    func withBarcode(_ barcode: DetectedBarcode?) -> CaptureItem {
        CaptureItem(
            url: url,
            fileName: fileName,
            modificationDate: modificationDate,
            fileSize: fileSize,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            isVideo: isVideo,
            duration: duration,
            hasEventLog: hasEventLog,
            ocrText: ocrText,
            hasOCRSidecar: hasOCRSidecar,
            windowName: windowName,
            barcode: barcode,
            tags: tags
        )
    }

    func renamed(to newURL: URL) -> CaptureItem {
        CaptureItem(
            url: newURL,
            fileName: newURL.lastPathComponent,
            modificationDate: modificationDate,
            fileSize: fileSize,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            isVideo: isVideo,
            duration: duration,
            hasEventLog: hasEventLog,
            ocrText: ocrText,
            hasOCRSidecar: hasOCRSidecar,
            windowName: windowName,
            barcode: barcode,
            tags: tags
        )
    }

    func withTags(_ newTags: [String]) -> CaptureItem {
        CaptureItem(
            url: url,
            fileName: fileName,
            modificationDate: modificationDate,
            fileSize: fileSize,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            isVideo: isVideo,
            duration: duration,
            hasEventLog: hasEventLog,
            ocrText: ocrText,
            hasOCRSidecar: hasOCRSidecar,
            windowName: windowName,
            barcode: barcode,
            tags: newTags
        )
    }

    private var customTitle: String? {
        let stem = fileNameStem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stem.isEmpty, !isAutoGeneratedFileName(stem) else { return nil }
        return stem
    }

    private func isAutoGeneratedFileName(_ stem: String) -> Bool {
        stem.wholeMatch(of: /MacSnap \d{4}-\d{2}-\d{2} at \d{2}\.\d{2}\.\d{2}(?: \d+)?/) != nil
            || RecordingFileNaming.isAutoGeneratedStem(stem)
            || stem.wholeMatch(of: /Screenshot \d{4}-\d{2}-\d{2} at \d{2}\.\d{2}\.\d{2}.*/) != nil
    }

    private var firstOCRLine: String? {
        ocrText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }
}
