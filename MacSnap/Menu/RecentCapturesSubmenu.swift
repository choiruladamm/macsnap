import SwiftUI

/// Native submenu showing the 5 latest captures with thumbnail, title, and relative time.
struct RecentCapturesSubmenu: View {
    let store: RecentCapturesStore
    let onOpenLibrary: () -> Void

    var body: some View {
        Menu("Recent Captures", systemImage: "clock") {
            Group {
                if store.entries.isEmpty {
                    Button("No Recent Captures", systemImage: "photo") {}
                        .disabled(true)
                } else {
                    ForEach(store.entries) { entry in
                        Button {
                            store.copy(entry)
                        } label: {
                            Label {
                                Text(entry.menuTitle)
                            } icon: {
                                Image(nsImage: entry.thumbnail)
                            }
                            Text(entry.relativeTime(relativeTo: store.referenceDate))
                        }
                    }
                }

                Divider()

                Button("Show All in Library…", systemImage: "photo.on.rectangle.angled", action: onOpenLibrary)
            }
            .labelStyle(.titleAndIcon)
        }
    }
}
