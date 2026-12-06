import SwiftUI

/// Compact header bar for the floating shelf displaying item count, edge-dock toggle, and hide button.
struct ShelfHeaderView: View {
    let itemCount: Int
    let dockedEdge: ShelfEdge
    let onToggleEdge: () -> Void
    let onClose: () -> Void
    var onDragEnded: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            Label("Shelf", systemImage: itemCount > 0 ? "tray.full" : "tray")
                .font(.headline)
                .foregroundStyle(.primary)
                .lineLimit(1)

            if itemCount > 0 {
                Text(itemCount, format: .number)
                    .font(.caption)
                    .bold()
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(.quinary, in: .capsule)
                    .accessibilityLabel("^[\(itemCount) item](inflect: true)")
            }

            Spacer(minLength: 4)

            HStack(spacing: 2) {
                Button(dockedEdge.toggleLabel, systemImage: dockedEdge.toggleSymbolName, action: onToggleEdge)
                    .help(dockedEdge.toggleLabel)
                    .frame(width: 26, height: 26)
                    .contentShape(.circle)

                Button("Hide Shelf", systemImage: "xmark", action: onClose)
                    .help("Hide Shelf (Esc)")
                    .frame(width: 26, height: 26)
                    .contentShape(.circle)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .controlSize(.small)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, ShelfLayout.headerHorizontalPadding)
        .frame(height: ShelfLayout.headerHeight)
        .contentShape(.rect)
        // Drag the header to move the shelf; on release it docks to the nearest side edge.
        .gesture(WindowDragGesture().onEnded { _ in onDragEnded() })
        .allowsWindowActivationEvents()
        .help("Drag to move the shelf")
    }
}
