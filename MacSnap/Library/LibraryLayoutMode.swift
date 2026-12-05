import Foundation

/// Presentation modes supported by the Library content area.
nonisolated enum LibraryLayoutMode: String, CaseIterable, Identifiable, Sendable {
    case grid
    case list

    var id: Self { self }

    var title: String {
        switch self {
        case .grid: "Grid"
        case .list: "List"
        }
    }

    var systemImage: String {
        switch self {
        case .grid: "square.grid.2x2"
        case .list: "list.bullet"
        }
    }
}
