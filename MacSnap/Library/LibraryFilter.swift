import Foundation

/// Sidebar filter scopes for narrowing captures by date, detected kind, or Finder tag.
nonisolated enum LibraryFilter: Identifiable, Hashable, Sendable {
    case all
    case today
    case thisWeek
    case recordings
    case withText
    case qrAndBarcodes
    case pinned
    case tag(String)

    static let dateFilters: [LibraryFilter] = [.all, .today, .thisWeek]
    static let kindFilters: [LibraryFilter] = [.recordings, .withText, .qrAndBarcodes, .pinned]
    static let builtInFilters: [LibraryFilter] = dateFilters + kindFilters

    var id: Self { self }

    var title: String {
        switch self {
        case .all: "All Captures"
        case .today: "Today"
        case .thisWeek: "This Week"
        case .recordings: "Recordings"
        case .withText: "With Text"
        case .qrAndBarcodes: "QR & Barcodes"
        case .pinned: "Pinned"
        case let .tag(name): name
        }
    }

    var systemImage: String {
        switch self {
        case .all: "photo.on.rectangle.angled"
        case .today: "sun.max"
        case .thisWeek: "calendar"
        case .recordings: "video"
        case .withText: "text.viewfinder"
        case .qrAndBarcodes: "qrcode"
        case .pinned: "pin"
        case .tag: "tag"
        }
    }

    var emptyTitle: String {
        switch self {
        case .all: "No Captures Yet"
        case .today: "No Captures Today"
        case .thisWeek: "No Captures This Week"
        case .recordings: "No Recordings Yet"
        case .withText: "No Captures With Text"
        case .qrAndBarcodes: "No QR Codes or Barcodes"
        case .pinned: "No Pinned Captures"
        case let .tag(name): "No Captures Tagged “\(name)”"
        }
    }

    var emptyDescription: String {
        switch self {
        case .all: "Screenshots and recordings you capture will appear here."
        case .today: "Captures taken today will appear here."
        case .thisWeek: "Captures from the past seven days will appear here."
        case .recordings: "Screen recordings you capture will appear here."
        case .withText: "Use Grab Text to capture images with searchable text."
        case .qrAndBarcodes: "Captures containing QR codes or barcodes will appear here."
        case .pinned: "Pin any capture to keep it floating on screen."
        case .tag: "Add this Finder tag from the context menu or Finder to see captures here."
        }
    }

    func matches(
        _ item: CaptureItem,
        pinnedURLs: Set<URL>,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> Bool {
        switch self {
        case .all:
            true
        case .today:
            calendar.isDateInToday(item.modificationDate)
        case .thisWeek:
            Self.isWithinPastWeek(item.modificationDate, now: now, calendar: calendar)
        case .recordings:
            item.isVideo
        case .withText:
            item.hasOCRSidecar
        case .qrAndBarcodes:
            item.hasBarcode
        case .pinned:
            pinnedURLs.contains(item.standardizedURL)
        case let .tag(name):
            item.tags.contains(name)
        }
    }

    private static func isWithinPastWeek(_ date: Date, now: Date, calendar: Calendar) -> Bool {
        let startOfToday = calendar.startOfDay(for: now)
        guard let weekStart = calendar.date(byAdding: .day, value: -6, to: startOfToday) else {
            return calendar.isDate(date, equalTo: now, toGranularity: .weekOfYear)
        }
        return date >= weekStart
    }
}
