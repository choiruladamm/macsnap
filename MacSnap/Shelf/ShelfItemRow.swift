import SwiftUI

/// Single file row in the shelf showing a QuickLook/workspace thumbnail, filename, metadata,
/// single-item drag-out support, hover remove button, and context menu.
struct ShelfItemRow: View {
    let item: ShelfItem
    let thumbnailCache: ShelfThumbnailCache
    let onOpen: () -> Void
    let onCopy: () -> Void
    let onReveal: () -> Void
    let onRemove: () -> Void

    @State private var thumbnail: NSImage?
    @State private var isHovered = false
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        rowContent
            .modifier(ShelfItemDraggableModifier(item: item, thumbnail: resolvedThumbnail))
            .contextMenu {
                if !item.isMissing {
                    Button("Open", systemImage: "arrow.up.forward.square", action: onOpen)
                    Button("Copy File", systemImage: "doc.on.doc", action: onCopy)
                    Button("Reveal in Finder", systemImage: "folder", action: onReveal)
                    Divider()
                }
                Button("Remove from Shelf", systemImage: "xmark.circle", role: .destructive, action: onRemove)
            }
            .task(id: item.cacheKey) {
                await loadThumbnail()
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(accessibilityLabelText)
            .accessibilityAction(named: "Open", onOpen)
            .accessibilityAction(named: "Reveal in Finder", onReveal)
            .accessibilityAction(named: "Remove from Shelf", onRemove)
    }

    private var rowContent: some View {
        HStack(spacing: 10) {
            thumbnailView

            VStack(alignment: .leading, spacing: 2) {
                Text(item.fileName)
                    .font(.callout)
                    .foregroundStyle(item.isMissing ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(item.subtitleText)
                    .font(.caption)
                    .foregroundStyle(item.isMissing ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button("Remove \(item.fileName)", systemImage: "xmark.circle.fill", action: onRemove)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .foregroundStyle(.secondary)
                .help("Remove from Shelf")
                .frame(width: 24, height: 24)
                .contentShape(.circle)
                .opacity(isHovered || item.isMissing ? 1 : 0.45)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .background(
            isHovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.quinary),
            in: .rect(cornerRadius: ShelfLayout.itemCornerRadius)
        )
        .overlay {
            RoundedRectangle(cornerRadius: ShelfLayout.itemCornerRadius)
                .strokeBorder(
                    item.isMissing ? AnyShapeStyle(.red.opacity(0.45)) : AnyShapeStyle(.separator.opacity(0.7)),
                    lineWidth: 1
                )
        }
        .contentShape(.rect(cornerRadius: ShelfLayout.itemCornerRadius))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: isHovered)
        .onHover { isHovered = $0 }
    }

    private var thumbnailView: some View {
        ZStack {
            if item.isMissing {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title3)
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
            } else if let image = resolvedThumbnail {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .accessibilityHidden(true)
            } else {
                Image(systemName: item.isDirectory ? "folder" : "doc")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: ShelfLayout.thumbnailSize, height: ShelfLayout.thumbnailSize)
        .background(.quinary, in: .rect(cornerRadius: ShelfLayout.thumbnailCornerRadius))
        .clipShape(.rect(cornerRadius: ShelfLayout.thumbnailCornerRadius))
        .overlay {
            RoundedRectangle(cornerRadius: ShelfLayout.thumbnailCornerRadius)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
        }
    }

    private var resolvedThumbnail: NSImage? {
        if item.isMissing {
            return nil
        }
        return thumbnail ?? thumbnailCache.cachedImage(for: item) ?? thumbnailCache.dragImage(for: item)
    }

    private var accessibilityLabelText: String {
        "\(item.fileName), \(item.subtitleText)"
    }

    private func loadThumbnail() async {
        let loaded = await thumbnailCache.thumbnail(for: item, scale: displayScale)
        guard !Task.isCancelled else { return }
        thumbnail = loaded
    }
}
