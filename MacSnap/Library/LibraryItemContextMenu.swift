import SwiftUI

/// Shared context menu for single or multi-selected captures in both Grid and List views.
struct LibraryItemContextMenu: View {
    let items: [CaptureItem]
    let customTagNames: [String]
    let onOpenInDefaultApp: ([CaptureItem]) -> Void
    let onEditRecording: (CaptureItem) -> Void
    let onCopy: ([CaptureItem]) -> Void
    let onPin: ([CaptureItem]) -> Void
    let onRename: (CaptureItem) -> Void
    let onToggleTag: (String, [CaptureItem]) -> Void
    let onAddCustomTag: ([CaptureItem]) -> Void
    let onReveal: ([CaptureItem]) -> Void
    let onTrash: ([CaptureItem]) -> Void

    private var count: Int { items.count }
    private var isBulk: Bool { count > 1 }
    private var hasPinnableItems: Bool { items.contains { !$0.isVideo } }
    private var bulkOpenTitle: String {
        items.contains(where: \.canEditInRecordingEditor) ? "Open \(count) in Default App" : "Open \(count) Items"
    }
    private var copyTitle: String {
        if isBulk {
            items.allSatisfy(\.isVideo) ? "Copy \(count) Files" : "Copy \(count) Items"
        } else {
            "Copy"
        }
    }

    var body: some View {
        if !items.isEmpty {
            if !isBulk, let single = items.first, single.canEditInRecordingEditor {
                Button("Edit Recording", systemImage: "slider.horizontal.3") {
                    onEditRecording(single)
                }
                Button("Open in Default App", systemImage: "arrow.up.forward.square") {
                    onOpenInDefaultApp([single])
                }
            } else {
                Button(
                    isBulk ? bulkOpenTitle : "Open",
                    systemImage: "arrow.up.forward.square"
                ) {
                    onOpenInDefaultApp(items)
                }
            }
            Button(
                copyTitle,
                systemImage: "doc.on.doc"
            ) {
                onCopy(items)
            }
            if hasPinnableItems {
                Button(
                    isBulk ? "Pin Captures" : "Pin",
                    systemImage: "pin"
                ) {
                    onPin(items)
                }
            }
            if !isBulk, let single = items.first {
                Button("Rename", systemImage: "pencil") {
                    onRename(single)
                }
            }
            Menu("Tags", systemImage: "tag") {
                ForEach(FinderTag.standardNames, id: \.self) { tag in
                    tagButton(tag)
                }

                if !customTagNames.isEmpty {
                    Divider()
                    ForEach(customTagNames, id: \.self) { tag in
                        tagButton(tag)
                    }
                }

                Divider()
                Button("New Tag…", systemImage: "plus") {
                    onAddCustomTag(items)
                }
            }
            Divider()
            Button(
                isBulk ? "Reveal \(count) in Finder" : "Reveal in Finder",
                systemImage: "folder"
            ) {
                onReveal(items)
            }
            Divider()
            Button(
                isBulk ? "Move \(count) Items to Trash" : "Move to Trash",
                systemImage: "trash",
                role: .destructive
            ) {
                onTrash(items)
            }
        }
    }

    private func tagButton(_ tag: String) -> some View {
        let appliedCount = items.count { $0.tags.contains(tag) }
        let symbolName: String = if appliedCount == items.count {
            "checkmark.circle.fill"
        } else if appliedCount > 0 {
            "minus.circle.fill"
        } else if FinderTag.color(for: tag) != nil {
            "circle.fill"
        } else {
            "tag"
        }

        return Button {
            onToggleTag(tag, items)
        } label: {
            Label(tag, systemImage: symbolName)
        }
    }
}
