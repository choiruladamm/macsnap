import SwiftUI

struct LibraryGridItem: View {
    let item: CaptureItem
    let thumbnailCache: ThumbnailCache

    @State private var thumbnail: CGImage?
    @State private var didFail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                if let image = thumbnail ?? thumbnailCache.cachedImage(for: item) {
                    Image(decorative: image, scale: 1.0)
                        .resizable()
                        .scaledToFit()
                        .padding(4)
                } else if didFail {
                    Image(systemName: "photo")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .aspectRatio(16 / 10, contentMode: .fit)
            .background(.quaternary, in: .rect(cornerRadius: 8))
            .clipShape(.rect(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(.quaternary)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.fileName)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(item.modificationDate, format: .dateTime.month(.abbreviated).day().hour().minute())
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(.rect)
        .onTapGesture(count: 2, perform: openItem)
        .contextMenu {
            Button("Open", systemImage: "arrow.up.forward.square", action: openItem)
            Button("Copy", systemImage: "doc.on.doc", action: copyItem)
            Button("Pin", systemImage: "pin", action: pinItem)
            Divider()
            Button("Reveal in Finder", systemImage: "folder", action: revealItem)
        }
        .task(id: item.cacheKey) {
            await loadThumbnail()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.fileName)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, openItem)
        .accessibilityAction(named: "Open", openItem)
        .accessibilityAction(named: "Copy", copyItem)
        .accessibilityAction(named: "Pin", pinItem)
        .accessibilityAction(named: "Reveal in Finder", revealItem)
    }

    private func loadThumbnail() async {
        didFail = false
        let loaded = await thumbnailCache.image(for: item)
        guard !Task.isCancelled else { return }
        thumbnail = loaded
        didFail = (loaded == nil)
    }

    private func openItem() {
        NSWorkspace.shared.open(item.url)
    }

    private func copyItem() {
        Clipboard.copyPNG(at: item.url)
    }

    private func pinItem() {
        PinPanel.show(imageAt: item.url)
    }

    private func revealItem() {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }
}
