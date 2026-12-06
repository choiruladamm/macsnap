import Foundation
import Observation

/// Tracks currently open floating pin panels so SwiftUI views can observe the count and pinned URLs.
@Observable
final class PinStore {
    static let shared = PinStore()

    private(set) var openPanels: Set<PinPanel> = []
    private var urlChangeRevision = 0

    var count: Int {
        openPanels.count
    }

    var pinnedURLs: Set<URL> {
        _ = urlChangeRevision
        return Set(openPanels.map { $0.imageURL.standardizedFileURL })
    }

    private init() {}

    func add(_ panel: PinPanel) {
        openPanels.insert(panel)
    }

    func remove(_ panel: PinPanel) {
        openPanels.remove(panel)
    }

    func closeAll() {
        for panel in Array(openPanels) {
            panel.close()
        }
    }

    /// Closes any open pins whose source image is in `urls` (standardized file URLs).
    /// Closing pins of trashed captures prevents stale Copy / Reveal actions and keeps the Pinned filter accurate.
    func closePanels(for urls: Set<URL>) {
        guard !urls.isEmpty else { return }
        for panel in Array(openPanels) where urls.contains(panel.imageURL.standardizedFileURL) {
            panel.close()
        }
    }

    /// Updates any open pin referencing `oldURL` so Copy, Reveal, and the Pinned filter follow a renamed file.
    func updateImageURL(from oldURL: URL, to newURL: URL) {
        let oldStandardized = oldURL.standardizedFileURL
        var didUpdate = false
        for panel in openPanels where panel.imageURL.standardizedFileURL == oldStandardized {
            panel.updateImageURL(newURL)
            didUpdate = true
        }
        if didUpdate {
            urlChangeRevision += 1
        }
    }
}
