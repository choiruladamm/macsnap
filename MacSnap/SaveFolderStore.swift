import Foundation
import Observation
import OSLog

/// Observable source of truth for the active save folder, persisting custom selections and handling fallback.
@Observable
final class SaveFolderStore {
    static let shared = SaveFolderStore()

    private static let logger = Logger(subsystem: "com.choiruladamm.macsnap", category: "save-folder")

    private(set) var url: URL
    private(set) var statusMessage: String?

    @ObservationIgnored private var pendingFallbackNotificationBody: String?

    var displayPath: String {
        SaveFolder.displayPath(for: url)
    }

    var fullPath: String {
        url.path(percentEncoded: false)
    }

    var isCustom: Bool {
        !SaveFolder.isDefault(url)
    }

    init() {
        self.url = SaveFolder.defaultURL
        resolveStoredSelection(postNotification: false)
    }

    /// Re-reads the persisted preference, validates writability, and falls back to default when unavailable.
    func refresh(postNotification: Bool = true) {
        resolveStoredSelection(postNotification: postNotification)
    }

    /// Validates and persists a folder chosen by the user. Keeps the current valid folder if selection fails.
    func chooseFolder(_ candidateURL: URL) {
        let standardized = candidateURL.standardizedFileURL
        if SaveFolder.isDefault(standardized) {
            resetToDefault()
            return
        }

        if let failure = SaveFolder.validateCustomFolder(standardized) {
            // Re-validate the existing selection first in case it also vanished.
            resolveStoredSelection(postNotification: false)
            let rejectedPath = SaveFolder.displayPath(for: standardized)
            let destinationPath = displayPath
            let message = "Couldn’t use “\(rejectedPath)” because \(failure.reasonPhrase). Captures will save to \(destinationPath)."
            statusMessage = message
            Self.logger.warning("\(message, privacy: .public)")
            return
        }

        AppPreferences.setSaveFolderPath(standardized.path(percentEncoded: false))
        statusMessage = nil
        pendingFallbackNotificationBody = nil
        applyActiveURL(standardized)
    }

    /// Restores the default save folder (`~/Pictures/MacSnap`) without moving existing files.
    func resetToDefault() {
        AppPreferences.setSaveFolderPath(nil)
        statusMessage = nil
        pendingFallbackNotificationBody = nil
        SaveFolder.ensureDefaultDirectoryExists()
        applyActiveURL(SaveFolder.defaultURL)
    }

    func dismissStatusMessage() {
        statusMessage = nil
    }

    /// Posts any fallback notification recorded during app startup once `UNUserNotificationCenter` is ready.
    func postPendingFallbackNotificationIfNeeded() {
        guard let body = pendingFallbackNotificationBody else { return }
        pendingFallbackNotificationBody = nil
        Notifier.post("Save folder unavailable", body: body)
    }

    private func resolveStoredSelection(postNotification: Bool) {
        guard let storedPath = AppPreferences.saveFolderPath else {
            SaveFolder.ensureDefaultDirectoryExists()
            applyActiveURL(SaveFolder.defaultURL)
            return
        }

        let expanded = (storedPath as NSString).expandingTildeInPath
        let candidateURL = URL(filePath: expanded, directoryHint: .isDirectory).standardizedFileURL

        if SaveFolder.isDefault(candidateURL) {
            AppPreferences.setSaveFolderPath(nil)
            statusMessage = nil
            pendingFallbackNotificationBody = nil
            SaveFolder.ensureDefaultDirectoryExists()
            applyActiveURL(SaveFolder.defaultURL)
            return
        }

        if let failure = SaveFolder.validateCustomFolder(candidateURL) {
            let failedPath = SaveFolder.displayPath(for: candidateURL)
            let fallbackPath = SaveFolder.defaultDisplayPath
            let message = "Couldn’t use “\(failedPath)” because \(failure.reasonPhrase). Using \(fallbackPath) instead."
            Self.logger.warning("\(message, privacy: .public)")

            AppPreferences.setSaveFolderPath(nil)
            SaveFolder.ensureDefaultDirectoryExists()
            statusMessage = message
            applyActiveURL(SaveFolder.defaultURL)

            if postNotification {
                pendingFallbackNotificationBody = nil
                Notifier.post("Save folder unavailable", body: message)
            } else {
                pendingFallbackNotificationBody = message
            }
            return
        }

        statusMessage = nil
        pendingFallbackNotificationBody = nil
        applyActiveURL(candidateURL)
    }

    private func applyActiveURL(_ newURL: URL) {
        guard url != newURL else { return }
        url = newURL
        NotificationCenter.default.post(name: SaveFolder.didChangeNotification, object: newURL)
    }
}
