import Foundation
import Observation

/// Tracks currently open floating pin panels so SwiftUI views can observe the count and pinned URLs.
@Observable
final class PinStore {
    static let shared = PinStore()

    private(set) var openPanels: Set<PinPanel> = []

    var count: Int {
        openPanels.count
    }

    var pinnedURLs: Set<URL> {
        Set(openPanels.map { $0.imageURL.standardizedFileURL })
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
}
