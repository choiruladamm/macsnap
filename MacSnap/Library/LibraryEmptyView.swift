import SwiftUI

/// Context-aware empty and permission states for an empty library, empty search results, or an empty sidebar filter.
struct LibraryEmptyView: View {
    let hasAnyCaptures: Bool
    let hasScreenPermission: Bool
    let isSearching: Bool
    var searchText = ""
    let selectedFilter: LibraryFilter
    var captureAreaShortcutDescription: String? = nil
    let onCaptureArea: () -> Void
    let onOpenScreenPermission: () -> Void
    var onClearSearch: () -> Void = {}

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
            ContentUnavailableView {
                Label(searchEmptyTitle, systemImage: "magnifyingglass")
            } description: {
                Text("Text search covers screenshots only. Recordings match by title, filename, or tags.")
            } actions: {
                Button("Clear Search", action: onClearSearch)
            }
        } else {
            ContentUnavailableView(
                selectedFilter.emptyTitle,
                systemImage: selectedFilter.systemImage,
                description: Text(selectedFilter.emptyDescription)
            )
        }
    }

    private var searchEmptyTitle: String {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "No Results" : "No Results for “\(trimmed)”"
    }

    private var emptyLibraryHint: String {
        guard let captureAreaShortcutDescription, !captureAreaShortcutDescription.isEmpty else {
            return "Pick an action from the MacSnap menu bar."
        }
        return "Press \(captureAreaShortcutDescription) to capture an area, or pick an action from the MacSnap menu bar."
    }
}
