import Observation

/// Tracks currently open floating pin panels so SwiftUI views can observe the count.
@Observable
final class PinStore {
    static let shared = PinStore()

    private(set) var openPanels: Set<PinPanel> = []

    var count: Int {
        openPanels.count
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
