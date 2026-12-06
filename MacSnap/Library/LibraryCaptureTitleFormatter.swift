import Foundation

/// Derives consistent, readable titles for auto-generated MacSnap recordings and zoomed exports
/// using the start timestamp embedded in the filename rather than file modification time.
nonisolated enum LibraryCaptureTitleFormatter {
    static func recordingTitle(
        forFileName fileName: String,
        locale: Locale = .autoupdatingCurrent,
        calendar: Calendar = .current
    ) -> String? {
        guard let parsed = ParsedRecordingFileName.parse(fileName: fileName, calendar: calendar) else {
            return nil
        }
        return title(for: parsed, locale: locale, calendar: calendar)
    }

    static func recordingTitle(
        forStem stem: String,
        locale: Locale = .autoupdatingCurrent,
        calendar: Calendar = .current
    ) -> String? {
        guard let parsed = ParsedRecordingFileName.parse(stem: stem, calendar: calendar) else {
            return nil
        }
        return title(for: parsed, locale: locale, calendar: calendar)
    }

    static func title(
        for parsed: ParsedRecordingFileName,
        locale: Locale = .autoupdatingCurrent,
        calendar: Calendar = .current
    ) -> String {
        let prefix = parsed.isZoomedExport ? "Zoomed" : "Recording"
        let timestamp = parsed.startDate.formatted(
            Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
                .month(.abbreviated)
                .day()
                .hour()
                .minute()
                .second()
        )
        let base = "\(prefix) · \(timestamp)"
        if let collisionIndex = parsed.collisionIndex, collisionIndex >= 2 {
            return "\(base) (\(collisionIndex))"
        }
        return base
    }
}
