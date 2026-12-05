import Foundation

/// Sidebar filter scopes for narrowing captures by date or detected kind.
nonisolated enum LibraryFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all
    case today
    case thisWeek
    case withText
    case qrAndBarcodes
    case pinned

    static let dateFilters: [LibraryFilter] = [.all, .today, .thisWeek]
    static let kindFilters: [LibraryFilter] = [.withText, .qrAndBarcodes, .pinned]

    var id: Self { self }

    var title: String {
        switch self {
        case .all: "All Captures"
        case .today: "Today"
        case .thisWeek: "This Week"
        case .withText: "With Text"
        case .qrAndBarcodes: "QR & Barcodes"
        case .pinned: "Pinned"
        }
    }

    var systemImage: String {
        switch self {
        case .all: "photo.on.rectangle.angled"
        case .today: "sun.max"
        case .thisWeek: "calendar"
        case .withText: "text.viewfinder"
        case .qrAndBarcodes: "qrcode"
        case .pinned: "pin"
        }
    }

    var emptyTitle: String {
        switch self {
        case .all: "No Captures Yet"
        case .today: "No Captures Today"
        case .thisWeek: "No Captures This Week"
        case .withText: "No Captures With Text"
        case .qrAndBarcodes: "No QR Codes or Barcodes"
        case .pinned: "No Pinned Captures"
        }
    }

    var emptyDescription: String {
        switch self {
        case .all: "Screenshots you take will appear here."
        case .today: "Captures taken today will appear here."
        case .thisWeek: "Captures from the past seven days will appear here."
        case .withText: "Use Grab Text to capture images with searchable text."
        case .qrAndBarcodes: "Captures containing QR codes or barcodes will appear here."
        case .pinned: "Pin any capture to keep it floating on screen."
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
        case .withText:
            item.hasOCRSidecar
        case .qrAndBarcodes:
            item.hasBarcode
        case .pinned:
            pinnedURLs.contains(item.standardizedURL)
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
