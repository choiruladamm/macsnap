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
                description: Text(emptyLibraryHint)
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

    private var emptyLibraryHint: String {
        guard let shortcut = KeyboardShortcuts.getShortcut(for: .captureArea) else {
            return "Pick an action from the MacSnap menu bar."
        }
        return "Press \(shortcut.description) to capture an area, or pick an action from the MacSnap menu bar."
    }
}
