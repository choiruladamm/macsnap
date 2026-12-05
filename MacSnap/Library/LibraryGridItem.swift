import SwiftUI

struct LibraryGridItem: View {
    let item: CaptureItem
    let isSelected: Bool
    let thumbnailCache: ThumbnailCache
    let onSelect: () -> Void
    let onOpen: () -> Void
    let onCopy: () -> Void
    let onPin: () -> Void
    let onReveal: () -> Void

    @State private var thumbnail: CGImage?
    @State private var didFail = false
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                    .strokeBorder(
                        isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary),
                        lineWidth: isSelected ? 3 : 1
                    )
            }
            .draggable(item.url)
            .overlay(alignment: .bottom) {
                LibraryHoverActionBar(
                    onCopy: onCopy,
                    onPin: onPin,
                    onReveal: onReveal
                )
                .padding(6)
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered)
                .accessibilityHidden(!isHovered)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: isHovered)
            .onHover { isHovered = $0 }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.fileName)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 4) {
                    Text(item.modificationDate, format: .dateTime.month(.abbreviated).day().hour().minute())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if item.hasOCRSidecar {
                        Image(systemName: "text.viewfinder")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help("Searchable text")
                            .accessibilityLabel("Searchable text")
                    }
                }
            }
        }
        .contentShape(.rect)
        .onTapGesture(perform: onSelect)
        .simultaneousGesture(
            TapGesture(count: 2)
                .onEnded(handleDoubleClick)
        )
        .contextMenu {
            Button("Open", systemImage: "arrow.up.forward.square", action: onOpen)
            Button("Copy", systemImage: "doc.on.doc", action: onCopy)
            Button("Pin", systemImage: "pin", action: onPin)
            Divider()
            Button("Reveal in Finder", systemImage: "folder", action: onReveal)
        }
        .task(id: item.cacheKey) {
            await loadThumbnail()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.fileName)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, onOpen)
        .accessibilityAction(named: "Open", onOpen)
        .accessibilityAction(named: "Copy", onCopy)
        .accessibilityAction(named: "Pin", onPin)
        .accessibilityAction(named: "Reveal in Finder", onReveal)
    }

    private func loadThumbnail() async {
        didFail = false
        let loaded = await thumbnailCache.image(for: item)
        guard !Task.isCancelled else { return }
        thumbnail = loaded
        didFail = (loaded == nil)
    }

    private func handleDoubleClick() {
        onSelect()
        onOpen()
    }
}
