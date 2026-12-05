import KeyboardShortcuts
import SwiftUI

/// Context-aware empty states for an empty library, empty search results, or an empty sidebar filter.
struct LibraryEmptyView: View {
    let hasAnyCaptures: Bool
    let isSearching: Bool
    let selectedFilter: LibraryFilter

    var body: some View {
        if !hasAnyCaptures {
            ContentUnavailableView(
                "No Captures Yet",
                systemImage: "photo.on.rectangle.angled",
                description: Text("Press \(captureAreaShortcutHint) to capture an area, or pick an action from the MacSnap menu bar.")
            )
        } else if isSearching {
            ContentUnavailableView.search
        } else {
            ContentUnavailableView(
                selectedFilter.emptyTitle,
                systemImage: selectedFilter.systemImage,
                description: Text(selectedFilter.emptyDescription)
            )
        }
    }

    private var captureAreaShortcutHint: String {
        KeyboardShortcuts.getShortcut(for: .captureArea)?.description ?? "⌥⇧1"
    }
}
