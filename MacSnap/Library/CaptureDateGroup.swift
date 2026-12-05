import Foundation

/// A single calendar-day section of captures ordered newest-first.
nonisolated struct CaptureDateGroup: Identifiable, Equatable, Sendable {
    let day: Date
    let title: String
    let items: [CaptureItem]

    var id: Date { day }

    static func group(
        _ items: [CaptureItem],
        now: Date = .now,
        calendar: Calendar = .current
    ) -> [CaptureDateGroup] {
        guard !items.isEmpty else { return [] }

        var groups: [CaptureDateGroup] = []
        var currentDay: Date?
        var currentItems: [CaptureItem] = []

        for item in items {
            let day = calendar.startOfDay(for: item.modificationDate)
            if day == currentDay {
                currentItems.append(item)
            } else {
                if let previousDay = currentDay, !currentItems.isEmpty {
                    groups.append(
                        CaptureDateGroup(
                            day: previousDay,
                            title: sectionTitle(for: previousDay, now: now, calendar: calendar),
                            items: currentItems
                        )
                    )
                }
                currentDay = day
                currentItems = [item]
            }
        }

        if let lastDay = currentDay, !currentItems.isEmpty {
            groups.append(
                CaptureDateGroup(
                    day: lastDay,
                    title: sectionTitle(for: lastDay, now: now, calendar: calendar),
                    items: currentItems
                )
            )
        }

        return groups
    }

    static func sectionTitle(
        for day: Date,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> String {
        if calendar.isDateInToday(day) {
            return "Today"
        }
        if calendar.isDateInYesterday(day) {
            return "Yesterday"
        }

        let startOfToday = calendar.startOfDay(for: now)
        if let daysAgo = calendar.dateComponents([.day], from: day, to: startOfToday).day,
           daysAgo > 1, daysAgo < 7 {
            return day.formatted(.dateTime.weekday(.wide))
        }

        if calendar.isDate(day, equalTo: now, toGranularity: .year) {
            return day.formatted(.dateTime.month(.abbreviated).day())
        }
        return day.formatted(.dateTime.month(.abbreviated).day().year())
    }
}
