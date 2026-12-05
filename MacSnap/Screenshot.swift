import Foundation

enum Screenshot {
    /// Captures to the save folder and, by default, copies the PNG to the clipboard.
    /// Returns nil when the user cancels (Esc), leaving no file behind.
    @discardableResult
    static func capture(_ mode: CaptureMode, copyToClipboard: Bool = true) async -> URL? {
        let url = SaveFolder.url.appending(path: fileName(for: .now))
        let status = await run("/usr/sbin/screencapture", mode.arguments + [url.path])
        guard status == 0, FileManager.default.fileExists(atPath: url.path) else { return nil }
        if copyToClipboard { Clipboard.copyPNG(at: url) }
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
