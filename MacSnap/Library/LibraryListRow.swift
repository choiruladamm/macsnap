import SwiftUI

/// Single table row for Library list mode showing thumbnail, title, kind, date, and pixel size.
/// Selection styling is provided natively by the enclosing `List` so text stays readable across
/// all accent colors, light/dark mode, and Increase Contrast.
struct LibraryListRow: View {
    let item: CaptureItem
    let isSelected: Bool
    let isPinned: Bool
    let isRenaming: Bool
    @Binding var renameDraft: String
    let showsFileSize: Bool
    let thumbnailCache: ThumbnailCache
    let onCommitRename: () -> Void
    let onCancelRename: () -> Void

    @State private var thumbnail: CGImage?
    @State private var didFail = false

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                if let image = thumbnail ?? thumbnailCache.cachedImage(for: item) {
                    Image(decorative: image, scale: 1.0)
                        .resizable()
                        .scaledToFit()
                } else if didFail {
                    Image(systemName: item.isVideo ? "video" : "photo")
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
                if isRenaming {
                    LibraryRenameField(
                        text: $renameDraft,
                        font: .body,
                        onCommit: onCommitRename,
                        onCancel: onCancelRename
                    )
                } else {
                    Text(item.displayTitle)
                        .font(.body)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                if !isRenaming {
                    LibraryTagDotsView(tags: item.tags)
                }

                if isPinned {
                    Image(systemName: "pin.fill")
                        .font(.caption)
                        .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
                        .help("Pinned")
                        .accessibilityLabel("Pinned")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Label(item.kind.title, systemImage: item.kind.systemImage)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 100, alignment: .leading)

            Text(item.modificationDate, format: .dateTime.month(.abbreviated).day().hour().minute())
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .frame(width: 128, alignment: .leading)

            Text(showsFileSize ? item.fileSizeText : (item.pixelSizeText ?? "—"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .frame(width: 92, alignment: .trailing)
        }
        .padding(.vertical, 3)
        .contentShape(.rect)
        .draggable(item.url)
        .task(id: item.cacheKey) {
            await loadThumbnail()
        }
        .accessibilityElement(children: isRenaming ? .contain : .combine)
        .accessibilityLabel(accessibilityLabelText)
    }

    private var accessibilityLabelText: String {
        var parts = [item.displayTitle, item.kind.title, item.subtitleText(showingFileSize: showsFileSize)]
        if !item.tags.isEmpty {
            parts.append("Tags: \(item.tags.formatted())")
        }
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
}
