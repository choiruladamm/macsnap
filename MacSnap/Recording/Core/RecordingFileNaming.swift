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
        autoGeneratedTimestamp(from: stem) != nil
    }

    /// Parses the timestamp (and optional collision index) from a MacSnap auto-generated recording stem.
    static func autoGeneratedTimestamp(
        from stem: String,
        calendar: Calendar = .current
    ) -> (date: Date, collisionIndex: Int?)? {
        guard let match = stem.wholeMatch(
            of: /MacSnap Recording (\d{4})-(\d{2})-(\d{2}) at (\d{2})\.(\d{2})\.(\d{2})(?: (\d+))?/
        ) else {
            return nil
        }
        guard
            let year = Int(match.1),
            let month = Int(match.2),
            let day = Int(match.3),
            let hour = Int(match.4),
            let minute = Int(match.5),
            let second = Int(match.6)
        else {
            return nil
        }
        // Filenames are always written in the Gregorian calendar; `calendar` only supplies the time zone.
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let components = DateComponents(
            calendar: gregorian,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        )
        guard let date = components.date else { return nil }
        let collisionIndex = match.7.flatMap { Int($0) }
        return (date, collisionIndex)
    }

    private static func timestampString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return formatter.string(from: date)
    }
}
