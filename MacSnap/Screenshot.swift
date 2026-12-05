import Foundation
import OSLog

enum Screenshot {
    static let didCaptureNotification = Notification.Name("com.choiruladamm.macsnap.didCapture")

    private static let logger = Logger(subsystem: "com.choiruladamm.macsnap", category: "capture")

    /// Captures to the save folder, applying user preferences for sound, clipboard, and notification.
    /// Returns nil when the user cancels (Esc), leaving no file behind.
    @discardableResult
    static func capture(
        _ mode: CaptureMode,
        copyToClipboard: Bool? = nil,
        postNotification: Bool? = nil
    ) async -> URL? {
        let shouldPlaySound = AppPreferences.playCaptureSound
        let shouldCopy = copyToClipboard ?? AppPreferences.copyToClipboard
        let shouldNotify = postNotification ?? AppPreferences.showCaptureNotification

        let folderURL = SaveFolder.prepareForCapture()
        let url = folderURL.appending(path: fileName(for: .now))
        let arguments = mode.arguments(playSound: shouldPlaySound) + [url.path]
        logger.debug("Running screencapture with arguments: \(arguments.joined(separator: " "), privacy: .public)")

        let status = await run("/usr/sbin/screencapture", arguments)
        guard status == 0, FileManager.default.fileExists(atPath: url.path) else { return nil }

        if shouldCopy {
            Clipboard.copyPNG(at: url)
        }
        if shouldNotify {
            let folderDisplayPath = SaveFolder.displayPath(for: folderURL)
            let body = shouldCopy
                ? "Copied to clipboard · \(folderDisplayPath)"
                : "Saved to \(folderDisplayPath)"
            Notifier.post("Screenshot saved", body: body)
        }

        NotificationCenter.default.post(name: didCaptureNotification, object: url)
        return url
    }

    static func fileName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "MacSnap \(formatter.string(from: date)).png"
    }

    private nonisolated static func run(_ path: String, _ arguments: [String]) async -> Int32 {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(filePath: path)
            process.arguments = arguments
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                continuation.resume(returning: -1)
            }
        }
    }
}
