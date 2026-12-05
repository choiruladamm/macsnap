import SwiftUI

/// Footer action bar with a multi-file "Drag All" handle, missing-item cleanup, and Clear All button.
struct ShelfFooterView: View {
    let existingCount: Int
    let missingCount: Int
    let dragEntriesProvider: () -> [(url: URL, image: NSImage)]
    let onRemoveMissing: () -> Void
    let onClear: () -> Void

    @State private var isDraggingAll = false
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        HStack(spacing: 8) {
            if existingCount > 0 {
                dragAllHandle
            }

            Spacer(minLength: 4)

            if missingCount > 0 {
                Button("Remove Missing", systemImage: "exclamationmark.triangle", action: onRemoveMissing)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .foregroundStyle(.red)
                    .help("Remove ^[\(missingCount) missing item](inflect: true)")
                    .frame(width: 26, height: 26)
                    .contentShape(.circle)
            }

            Button("Clear All", systemImage: "trash", role: .destructive, action: onClear)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .foregroundStyle(.secondary)
                .help("Clear all items from shelf")
        }
        .padding(.horizontal, ShelfLayout.headerHorizontalPadding)
        .frame(height: ShelfLayout.footerHeight)
    }

    private var dragAllTitle: String {
        existingCount == 1 ? "Drag Item" : "Drag All (\(existingCount))"
    }

    private var dragAllAccessibilityLabel: String {
        existingCount == 1
            ? "Drag 1 item to another app"
            : "Drag all \(existingCount) items to another app"
    }

    private var dragAllHandle: some View {
        Label(dragAllTitle, systemImage: "tray.and.arrow.up")
            .font(.callout)
            .monospacedDigit()
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                isDraggingAll ? AnyShapeStyle(.tint.opacity(0.24)) : AnyShapeStyle(.quaternary),
                in: .capsule
            )
            .overlay {
                Capsule()
                    .strokeBorder(
                        isDraggingAll ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator),
                        lineWidth: colorSchemeContrast == .increased ? 1.5 : 1
                    )
            }
            .accessibilityHidden(true)
            .overlay {
                ShelfMultiDragControl(
                    accessibilityLabel: dragAllAccessibilityLabel,
                    tooltip: "Drag to another app to drop all held files",
                    itemsProvider: dragEntriesProvider,
                    onDragStateChanged: { isDraggingAll = $0 }
                )
                .clipShape(.capsule)
            }
    }
}
