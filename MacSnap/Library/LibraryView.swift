import SwiftUI

struct LibraryView: View {
    private static let columns = [
        GridItem(.adaptive(minimum: 180, maximum: 240), spacing: 16),
    ]

    let openRequest: Int

    @State private var store = LibraryStore()
    @State private var reloadTrigger = 0
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        Group {
            if !store.filteredItems.isEmpty {
                ScrollView {
                    LazyVGrid(columns: Self.columns, spacing: 16) {
                        ForEach(store.filteredItems) { item in
                            LibraryGridItem(item: item, thumbnailCache: store.thumbnailCache)
                        }
                    }
                    .padding()
                }
            } else if !store.hasLoaded {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.items.isEmpty {
                ContentUnavailableView(
                    "No Captures Yet",
                    systemImage: "photo.on.rectangle.angled",
                    description: Text("Screenshots you take will appear here.")
                )
            } else {
                ContentUnavailableView.search(text: store.searchText)
            }
        }
        .frame(minWidth: 480, minHeight: 360)
        .searchable(text: $store.searchText, prompt: "Search captures and text")
        .task(id: reloadTrigger) {
            await store.reload()
        }
        .task {
            await observeAppActivation()
        }
        .onChange(of: controlActiveState) { _, newValue in
            if newValue == .key {
                reloadTrigger += 1
            }
        }
        .onChange(of: openRequest) {
            reloadTrigger += 1
        }
    }

    private func observeAppActivation() async {
        for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
            reloadTrigger += 1
        }
    }
}
