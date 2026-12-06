import Foundation

/// Sort orders available in the Library toolbar menu, persisted via `@AppStorage`.
nonisolated enum LibrarySortOrder: String, CaseIterable, Identifiable, Sendable {
    case dateNewest
    case dateOldest
    case name
    case size

    var id: Self { self }

    var title: String {
        switch self {
        case .dateNewest: "Date (Newest First)"
        case .dateOldest: "Date (Oldest First)"
        case .name: "Name"
        case .size: "Size"
        }
    }

    /// Date-based sorts group grid thumbnails under calendar-day headers; name and size sorts use a flat grid.
    var usesDateGroups: Bool {
        switch self {
        case .dateNewest, .dateOldest: true
        case .name, .size: false
        }
    }

    func sort(_ items: [CaptureItem]) -> [CaptureItem] {
        items.sorted { isOrderedBefore($0, $1) }
    }

    private func isOrderedBefore(_ lhs: CaptureItem, _ rhs: CaptureItem) -> Bool {
        switch self {
        case .dateNewest:
            if lhs.modificationDate != rhs.modificationDate {
                return lhs.modificationDate > rhs.modificationDate
            }
            return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedDescending
        case .dateOldest:
            if lhs.modificationDate != rhs.modificationDate {
                return lhs.modificationDate < rhs.modificationDate
            }
            return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedAscending
        case .name:
            let titleOrder = lhs.displayTitle.localizedStandardCompare(rhs.displayTitle)
            if titleOrder != .orderedSame {
                return titleOrder == .orderedAscending
            }
            return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedAscending
        case .size:
            if lhs.fileSize != rhs.fileSize {
                return lhs.fileSize > rhs.fileSize
            }
            if lhs.modificationDate != rhs.modificationDate {
                return lhs.modificationDate > rhs.modificationDate
            }
            return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedAscending
        }
    }
}
