import KeyboardShortcuts
import SwiftUI

/// Context-aware empty and permission states for an empty library, empty search results, or an empty sidebar filter.
struct LibraryEmptyView: View {
    let hasAnyCaptures: Bool
    let hasScreenPermission: Bool
    let isSearching: Bool
    let selectedFilter: LibraryFilter
    let onCaptureArea: () -> Void
    let onOpenScreenPermission: () -> Void

    var body: some View {
        if !hasAnyCaptures, !hasScreenPermission {
            ContentUnavailableView {
                Label("Screen Recording Access Needed", systemImage: "lock.shield")
            } description: {
                Text("Allow MacSnap in System Settings to capture screenshots and read text on screen.")
            } actions: {
                Button("Open System Settings…", action: onOpenScreenPermission)
                    .buttonStyle(.borderedProminent)
            }
        } else if !hasAnyCaptures {
            ContentUnavailableView {
                Label("No Captures Yet", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text(emptyLibraryHint)
            } actions: {
                Button("Capture Area", systemImage: "crop", action: onCaptureArea)
                    .buttonStyle(.borderedProminent)
            }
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
