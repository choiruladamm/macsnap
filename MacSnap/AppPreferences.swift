import Foundation

/// Centralized `@AppStorage` keys, defaults, and readers for user preferences.
enum AppPreferences {
    static let copyToClipboardKey = "copyToClipboardAfterCapture"
    static let playCaptureSoundKey = "playCaptureSound"
    static let showCaptureNotificationKey = "showCaptureNotification"
    static let saveFolderPathKey = "saveFolderPath"

    static let defaultCopyToClipboard = true
    static let defaultPlayCaptureSound = true
    static let defaultShowCaptureNotification = false

    static var copyToClipboard: Bool {
        bool(forKey: copyToClipboardKey, default: defaultCopyToClipboard)
    }

    static var playCaptureSound: Bool {
        bool(forKey: playCaptureSoundKey, default: defaultPlayCaptureSound)
    }

    static var showCaptureNotification: Bool {
        bool(forKey: showCaptureNotificationKey, default: defaultShowCaptureNotification)
    }

    static var saveFolderPath: String? {
        let raw = UserDefaults.standard.string(forKey: saveFolderPathKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return if let raw, !raw.isEmpty {
            raw
        } else {
            nil
        }
    }

    static func setSaveFolderPath(_ path: String?) {
        let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            UserDefaults.standard.set(trimmed, forKey: saveFolderPathKey)
        } else {
            UserDefaults.standard.removeObject(forKey: saveFolderPathKey)
        }
    }

    private static func bool(forKey key: String, default defaultValue: Bool) -> Bool {
        if let value = UserDefaults.standard.object(forKey: key) as? Bool {
            value
        } else {
            defaultValue
        }
    }
}
