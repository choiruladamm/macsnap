import AppKit
import Foundation

/// A single item shown in the menu bar's Recent Captures submenu.
struct RecentCaptureEntry: Identifiable, Equatable {
    private static let maxTitleLength = 36

    let item: CaptureItem
    let thumbnail: NSImage

    var id: URL { item.id }

    var menuTitle: String {
        let title = item.displayTitle
        guard title.count > Self.maxTitleLength else { return title }
        return "\(title.prefix(Self.maxTitleLength - 1))…"
    }

    func relativeTime(relativeTo referenceDate: Date) -> String {
        if abs(referenceDate.timeIntervalSince(item.modificationDate)) < 60 {
            "Just now"
        } else {
            item.modificationDate.formatted(
                Date.RelativeFormatStyle(
                    presentation: .named,
                    unitsStyle: .abbreviated
                )
            )
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item && lhs.thumbnail === rhs.thumbnail
    }
}
