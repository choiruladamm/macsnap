import SwiftUI

/// Frameless capture thumbnail with outer selection ring, bottom-right hover capsule, and useful metadata.
struct LibraryGridItem: View {
    let item: CaptureItem
    let isSelected: Bool
    let isPinned: Bool
    let isRenaming: Bool
    @Binding var renameDraft: String
    let showsFileSize: Bool
    let actionTargets: [CaptureItem]
    let customTagNames: [String]
    let thumbnailCache: ThumbnailCache
    let onSelect: (NSEvent.ModifierFlags) -> Void
    let onOpen: ([CaptureItem]) -> Void
    let onOpenInDefaultApp: ([CaptureItem]) -> Void
    let onEditRecording: (CaptureItem) -> Void
    let onCopy: ([CaptureItem]) -> Void
    let onPin: ([CaptureItem]) -> Void
    let onRename: (CaptureItem) -> Void
    let onCommitRename: () -> Void
    let onCancelRename: () -> Void
    let onToggleTag: (String, [CaptureItem]) -> Void
    let onAddCustomTag: ([CaptureItem]) -> Void
    let onReveal: ([CaptureItem]) -> Void
    let onTrash: ([CaptureItem]) -> Void

    @State private var thumbnail: CGImage?
    @State private var didFail = false
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            draggableThumbnail
                .overlay(alignment: .topLeading) {
                    if isSelected && differentiateWithoutColor {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color(nsColor: .alternateSelectedControlTextColor), .tint)
                            .padding(6)
                            .accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if let durationText = item.durationText {
                        Label(durationText, systemImage: "video.fill")
                            .font(.caption2.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.68), in: .capsule)
                            .padding(8)
                            .accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    LibraryHoverActionBar(
                        isPinned: isPinned,
                        allowsPin: !item.isVideo,
                        targetCount: actionTargets.count,
                        onCopy: { onCopy(actionTargets) },
                        onPin: { onPin(actionTargets) },
                        onReveal: { onReveal(actionTargets) },
                        onTrash: { onTrash(actionTargets) }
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
                if isRenaming {
                    LibraryRenameField(
                        text: $renameDraft,
                        font: .callout,
                        onCommit: onCommitRename,
                        onCancel: onCancelRename
                    )
                } else {
                    Text(item.displayTitle)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                HStack(spacing: 4) {
                    if item.kind != .image {
                        Image(systemName: item.kind.systemImage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help(item.kind.title)
                            .accessibilityHidden(true)
                    }

                    Text(item.subtitleText(showingFileSize: showsFileSize))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)

                    if !item.tags.isEmpty || isPinned {
                        Spacer(minLength: 4)
                    }

                    LibraryTagDotsView(tags: item.tags)

                    if isPinned {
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
        .onTapGesture {
            guard !isRenaming else { return }
            onSelect(NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags)
        }
        .simultaneousGesture(
            TapGesture(count: 2)
                .onEnded(handleDoubleClick)
        )
        .contextMenu {
            LibraryItemContextMenu(
                items: actionTargets,
                customTagNames: customTagNames,
                onOpenInDefaultApp: onOpenInDefaultApp,
                onEditRecording: onEditRecording,
                onCopy: onCopy,
                onPin: onPin,
                onRename: onRename,
                onToggleTag: onToggleTag,
                onAddCustomTag: onAddCustomTag,
                onReveal: onReveal,
                onTrash: onTrash
            )
        }
        .task(id: item.cacheKey) {
            await loadThumbnail()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default) { onOpen(actionTargets) }
        .accessibilityAction(named: item.canEditInRecordingEditor ? "Open in Default App" : "Open") {
            onOpenInDefaultApp(actionTargets)
        }
        .accessibilityAction(named: "Edit Recording") {
            if item.canEditInRecordingEditor { onEditRecording(item) }
        }
        .accessibilityAction(named: "Copy") { onCopy(actionTargets) }
        .accessibilityAction(named: "Pin") { onPin(actionTargets) }
        .accessibilityAction(named: "Rename") { onRename(item) }
        .accessibilityAction(named: "Reveal in Finder") { onReveal(actionTargets) }
        .accessibilityAction(named: LibraryHoverActionBar.trashLabel(for: actionTargets.count)) { onTrash(actionTargets) }
    }

    @ViewBuilder
    private var draggableThumbnail: some View {
        if #available(macOS 26, *) {
            thumbnailCard.draggable(containerItemID: item.id)
        } else {
            thumbnailCard.draggable(item.url)
        }
    }

    private var thumbnailCard: some View {
        ZStack {
            if let image = thumbnail ?? thumbnailCache.cachedImage(for: item) {
                Image(decorative: image, scale: 1.0)
                    .resizable()
                    .scaledToFit()
            } else if didFail {
                Image(systemName: item.isVideo ? "video" : "photo")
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

    private func handleDoubleClick() {
        guard !isRenaming else { return }
        let modifiers = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        // Ignore Command/Shift multi-select clicks that happen rapidly in succession.
        guard !modifiers.contains(.command), !modifiers.contains(.shift) else { return }
        onSelect([])
        onOpen([item])
    }
}
