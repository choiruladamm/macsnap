import Foundation

/// File naming, collision resolution, and sidecar path conventions for screen recordings.
///
/// File layout in the save folder:
/// - Raw master video: `MacSnap Recording YYYY-MM-DD at HH.mm.ss.mp4`
/// - F8a event log sidecar: `MacSnap Recording YYYY-MM-DD at HH.mm.ss.events.json`
/// - F8c edit project sidecar (future): `MacSnap Recording YYYY-MM-DD at HH.mm.ss.macsnap-edit.json`
nonisolated enum RecordingFileNaming {
    static let videoFileExtension = "mp4"
    static let gifFileExtension = "gif"
    static let supportedVideoExtensions: Set<String> = ["mp4", "mov"]
    static let eventsSidecarSuffix = ".events.json"
    static let editProjectSidecarSuffix = ".macsnap-edit.json"
    static let zoomedExportSuffix = " (zoomed)"
    static let mp4ExportTempPrefix = ".macsnap-export-"
    static let gifExportTempPrefix = ".macsnap-gif-"
    static let standardCapturePermissions = 0o644

    /// Normalizes a saved recording or export file to `0644` (`rw-r--r--`), matching screenshots
    /// and sidecar files (overriding `SCRecordingOutput`'s default `0600`).
    static func applyStandardFilePermissions(to url: URL) {
        try? FileManager.default.setAttributes(
            [.posixPermissions: standardCapturePermissions],
            ofItemAtPath: url.path(percentEncoded: false)
        )
    }

    /// Returns a collision-free `<name>.gif` URL next to `masterVideoURL`.
    ///
    /// Never overwrites an existing export.
    static func gifExportURL(
        for masterVideoURL: URL,
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
    ) -> URL {
        let folder = masterVideoURL.deletingLastPathComponent()
        let stem = masterVideoURL.deletingPathExtension().lastPathComponent

        let firstCandidate = folder.appending(path: "\(stem).\(gifFileExtension)")
        if !fileExists(firstCandidate) {
            return firstCandidate
        }

        var suffix = 2
        while true {
            let candidate = folder.appending(path: "\(stem) \(suffix).\(gifFileExtension)")
            if !fileExists(candidate) {
                return candidate
            }
            suffix += 1
        }
    }

    /// Returns a collision-free `<name> (zoomed).mp4` URL next to `masterVideoURL`.
    ///
    /// Never returns `masterVideoURL` and never overwrites an existing export.
    static func zoomedExportURL(
        for masterVideoURL: URL,
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
    ) -> URL {
        let folder = masterVideoURL.deletingLastPathComponent()
        let stem = masterVideoURL.deletingPathExtension().lastPathComponent
        let baseStem = "\(stem)\(zoomedExportSuffix)"

        let firstCandidate = folder.appending(path: "\(baseStem).\(videoFileExtension)")
        if !fileExists(firstCandidate) {
            return firstCandidate
        }

        var suffix = 2
        while true {
            let candidate = folder.appending(path: "\(baseStem) \(suffix).\(videoFileExtension)")
            if !fileExists(candidate) {
                return candidate
            }
            suffix += 1
        }
    }

    static func fileName(for date: Date, collisionIndex: Int? = nil) -> String {
        let base = "MacSnap Recording \(timestampString(for: date))"
        if let collisionIndex, collisionIndex >= 2 {
            return "\(base) \(collisionIndex).\(videoFileExtension)"
        }
        return "\(base).\(videoFileExtension)"
    }

    /// Returns a collision-free `.mp4` URL inside `folder`, checking both the video file
    /// and its `.events.json` sidecar so neither overwrites an existing capture.
    static func uniqueVideoURL(
        in folder: URL,
        for date: Date = .now,
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
    ) -> URL {
        let firstCandidate = folder.appending(path: fileName(for: date))
        if !fileExists(firstCandidate), !fileExists(eventsSidecarURL(for: firstCandidate)) {
            return firstCandidate
        }

        var suffix = 2
        while true {
            let candidate = folder.appending(path: fileName(for: date, collisionIndex: suffix))
            if !fileExists(candidate), !fileExists(eventsSidecarURL(for: candidate)) {
                return candidate
            }
            suffix += 1
        }
    }

    static func eventsSidecarURL(for videoURL: URL) -> URL {
        let stem = videoURL.deletingPathExtension().lastPathComponent
        return videoURL.deletingLastPathComponent().appending(path: "\(stem)\(eventsSidecarSuffix)")
    }

    static func editProjectSidecarURL(for videoURL: URL) -> URL {
        let stem = videoURL.deletingPathExtension().lastPathComponent
        return videoURL.deletingLastPathComponent().appending(path: "\(stem)\(editProjectSidecarSuffix)")
    }

    /// Returns all known sidecar URLs associated with a recording video URL (F8a event log and F8c edit project).
    static func allSidecarURLs(for videoURL: URL) -> [URL] {
        [
            eventsSidecarURL(for: videoURL),
            editProjectSidecarURL(for: videoURL),
        ]
    }

    static func isRecordingFile(_ url: URL) -> Bool {
        supportedVideoExtensions.contains(url.pathExtension.lowercased())
    }

    static func isAutoGeneratedStem(_ stem: String) -> Bool {
        parsedAutoGeneratedStem(stem) != nil
    }

    /// True for rendered zoomed exports such as `… (zoomed)` or `… (zoomed) 2`.
    static func isZoomedExportStem(_ stem: String) -> Bool {
        stem.trimmingCharacters(in: .whitespacesAndNewlines)
            .wholeMatch(of: /.+ \(zoomed\)(?: \d+)?/) != nil
    }

    /// Parses the timestamp, export kind, and optional collision index from a MacSnap auto-generated
    /// recording or zoomed-export stem.
    ///
    /// Filenames are always written in the Gregorian calendar (`en_US_POSIX`); `calendar` only supplies
    /// the time zone. Calendar-invalid dates (e.g. Feb 31) return `nil`.
    static func parsedAutoGeneratedStem(
        _ stem: String,
        calendar: Calendar = .current
    ) -> ParsedRecordingFileName? {
        let trimmed = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = /MacSnap Recording (?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2}) at (?<hour>\d{2})\.(?<minute>\d{2})\.(?<second>\d{2})(?: (?<masterCollision>\d+))?(?<zoomed> \(zoomed\))?(?: (?<exportCollision>\d+))?/
        guard let match = trimmed.wholeMatch(of: pattern),
              let year = Int(match.output.year),
              let month = Int(match.output.month),
              let day = Int(match.output.day),
              let hour = Int(match.output.hour),
              let minute = Int(match.output.minute),
              let second = Int(match.output.second) else {
            return nil
        }

        // Filenames are always written in the Gregorian calendar; `calendar` only supplies the time zone.
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let components = DateComponents(
            calendar: gregorian,
            timeZone: gregorian.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        )
        guard let date = gregorian.date(from: components) else { return nil }
        let roundTrip = gregorian.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard roundTrip.year == year,
              roundTrip.month == month,
              roundTrip.day == day,
              roundTrip.hour == hour,
              roundTrip.minute == minute,
              roundTrip.second == second else {
            return nil
        }

        let isZoomedExport = match.output.zoomed != nil
        let exportCollision = match.output.exportCollision.flatMap { Int($0) }
        let masterCollision = match.output.masterCollision.flatMap { Int($0) }
        let collisionIndex = exportCollision ?? masterCollision

        return ParsedRecordingFileName(
            startDate: date,
            isZoomedExport: isZoomedExport,
            collisionIndex: collisionIndex
        )
    }

    /// Parses the timestamp (and optional collision index) from a MacSnap auto-generated raw recording stem.
    static func autoGeneratedTimestamp(
        from stem: String,
        calendar: Calendar = .current
    ) -> (date: Date, collisionIndex: Int?)? {
        guard let parsed = parsedAutoGeneratedStem(stem, calendar: calendar),
              !parsed.isZoomedExport else {
            return nil
        }
        return (parsed.startDate, parsed.collisionIndex)
    }

    private static func timestampString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return formatter.string(from: date)
    }
}
