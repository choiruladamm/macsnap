import SwiftUI

/// Single table row for Library list mode showing thumbnail, title, kind, date, and pixel size.
struct LibraryListRow: View {
    let item: CaptureItem
    let isSelected: Bool
    let isPinned: Bool
    let isAlternateRow: Bool
    let thumbnailCache: ThumbnailCache
    let onSelect: () -> Void
    let onOpen: () -> Void
    let onCopy: () -> Void
    let onPin: () -> Void
    let onReveal: () -> Void

    @State private var thumbnail: CGImage?
    @State private var didFail = false
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                if let image = thumbnail ?? thumbnailCache.cachedImage(for: item) {
                    Image(decorative: image, scale: 1.0)
                        .resizable()
                        .scaledToFit()
                } else if didFail {
                    Image(systemName: "photo")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 48, height: 30)
            .background(.quinary, in: .rect(cornerRadius: 4))
            .clipShape(.rect(cornerRadius: 4))
            .overlay {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(.separator, lineWidth: 1)
            }

            HStack(spacing: 6) {
                Text(item.displayTitle)
                    .font(.body)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if isPinned {
                    Image(systemName: "pin.fill")
                        .font(.caption)
                        .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
                        .help("Pinned")
                        .accessibilityLabel("Pinned")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Label(item.kind.title, systemImage: item.kind.systemImage)
                .font(.callout)
                .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.9)) : AnyShapeStyle(.secondary))
                .lineLimit(1)
                .frame(width: 100, alignment: .leading)

            Text(item.modificationDate, format: .dateTime.month(.abbreviated).day().hour().minute())
                .font(.callout)
                .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.9)) : AnyShapeStyle(.secondary))
                .monospacedDigit()
                .lineLimit(1)
                .frame(width: 128, alignment: .leading)

            Text(item.pixelSizeText ?? "—")
                .font(.callout)
                .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.9)) : AnyShapeStyle(.secondary))
                .monospacedDigit()
                .lineLimit(1)
                .frame(width: 92, alignment: .trailing)
        }
        .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(rowBackground, in: .rect(cornerRadius: 6))
        .padding(.horizontal, 8)
        .contentShape(.rect)
        .draggable(item.url)
        .onHover { isHovered = $0 }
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
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, onOpen)
        .accessibilityAction(named: "Open", onOpen)
        .accessibilityAction(named: "Copy", onCopy)
        .accessibilityAction(named: "Pin", onPin)
        .accessibilityAction(named: "Reveal in Finder", onReveal)
    }

    private var rowBackground: AnyShapeStyle {
        if isSelected {
            AnyShapeStyle(.tint)
        } else if isHovered {
            AnyShapeStyle(.quaternary.opacity(0.5))
        } else if isAlternateRow {
            AnyShapeStyle(.quinary.opacity(0.5))
        } else {
            AnyShapeStyle(.clear)
        }
    }

    private var accessibilityLabelText: String {
        var parts = [item.displayTitle, item.kind.title, item.subtitleText]
        if isPinned {
            parts.append("Pinned")
        }
        return parts.joined(separator: ", ")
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
