import SwiftUI

/// Frameless capture thumbnail with outer selection ring, bottom-right hover capsule, and useful metadata.
struct LibraryGridItem: View {
    let item: CaptureItem
    let isSelected: Bool
    let isPinned: Bool
    let thumbnailCache: ThumbnailCache
    let onSelect: () -> Void
    let onOpen: () -> Void
    let onCopy: () -> Void
    let onPin: () -> Void
    let onReveal: () -> Void
    let onTrash: () -> Void

    @State private var thumbnail: CGImage?
    @State private var didFail = false
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                if let image = thumbnail ?? thumbnailCache.cachedImage(for: item) {
                    Image(decorative: image, scale: 1.0)
                        .resizable()
                        .scaledToFit()
                } else if didFail {
                    Image(systemName: "photo")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .aspectRatio(LibraryLayout.thumbnailAspectRatio, contentMode: .fit)
            .background(.quinary, in: .rect(cornerRadius: LibraryLayout.thumbnailCornerRadius))
            .clipShape(.rect(cornerRadius: LibraryLayout.thumbnailCornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: LibraryLayout.thumbnailCornerRadius)
                    .strokeBorder(.separator, lineWidth: 1)
            }
            .shadow(
                color: .black.opacity(colorScheme == .dark ? 0.34 : 0.12),
                radius: 4,
                y: 1.5
            )
            .draggable(item.url)
            .overlay(alignment: .topLeading) {
                if isSelected && differentiateWithoutColor {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color(nsColor: .alternateSelectedControlTextColor), .tint)
                        .padding(6)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                LibraryHoverActionBar(
                    isPinned: isPinned,
                    onCopy: onCopy,
                    onPin: onPin,
                    onReveal: onReveal,
                    onTrash: onTrash
                )
                .padding(8)
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered)
                .accessibilityHidden(!isHovered)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: isHovered)
            .onHover { isHovered = $0 }
            .padding(LibraryLayout.selectionRingPadding)
            .overlay {
                if isSelected {
                    RoundedRectangle(
                        cornerRadius: LibraryLayout.thumbnailCornerRadius + LibraryLayout.selectionRingPadding
                    )
                    .strokeBorder(.tint, lineWidth: LibraryLayout.selectionRingLineWidth)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayTitle)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 4) {
                    if item.kind != .image {
                        Image(systemName: item.kind.systemImage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help(item.kind.title)
                            .accessibilityHidden(true)
                    }

                    Text(item.subtitleText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)

                    if isPinned {
                        Spacer(minLength: 4)
                        Image(systemName: "pin.fill")
                            .font(.caption)
                            .foregroundStyle(.tint)
                            .help("Pinned")
                            .accessibilityLabel("Pinned")
                    }
                }
            }
            .padding(.horizontal, LibraryLayout.selectionRingPadding)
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
            Divider()
            Button("Move to Trash", systemImage: "trash", role: .destructive, action: onTrash)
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
        .accessibilityAction(named: "Move to Trash", onTrash)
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
