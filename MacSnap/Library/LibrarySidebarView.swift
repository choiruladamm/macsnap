import SwiftUI

/// Floating macOS sidebar listing date, kind, and Finder tag filters with live capture counts and a save-folder footer.
struct LibrarySidebarView: View {
    @Binding var selectedFilter: LibraryFilter
    let countsByFilter: [LibraryFilter: Int]
    let tagCounts: [LibraryTagCount]
    let saveFolderDisplayPath: String
    let onRevealSaveFolder: () -> Void

    var body: some View {
        List(selection: $selectedFilter) {
            ForEach(LibraryFilter.dateFilters) { filter in
                Label(filter.title, systemImage: filter.systemImage)
                    .badge(Text(count(for: filter), format: .number))
                    .tag(filter)
            }

            Section("Kinds") {
                ForEach(LibraryFilter.kindFilters) { filter in
                    Label(filter.title, systemImage: filter.systemImage)
                        .badge(Text(count(for: filter), format: .number))
                        .tag(filter)
                }
            }

            if !tagCounts.isEmpty {
                Section("Tags") {
                    ForEach(tagCounts) { tagCount in
                        Label {
                            Text(tagCount.name)
                        } icon: {
                            if let color = FinderTag.color(for: tagCount.name) {
                                Image(systemName: "circle.fill")
                                    .foregroundStyle(color)
                            } else {
                                Image(systemName: "tag")
                            }
                        }
                        .badge(Text(tagCount.count, format: .number))
                        .tag(LibraryFilter.tag(tagCount.name))
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(
            min: LibraryLayout.sidebarMinWidth,
            ideal: LibraryLayout.sidebarIdealWidth,
            max: LibraryLayout.sidebarMaxWidth
        )
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button(action: onRevealSaveFolder) {
                Label(saveFolderDisplayPath, systemImage: "folder")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Reveal save folder in Finder")
            .accessibilityLabel("Reveal \(saveFolderDisplayPath) in Finder")
        }
    }

    private func count(for filter: LibraryFilter) -> Int {
        countsByFilter[filter] ?? 0
    }
}
