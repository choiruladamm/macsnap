import SwiftUI

/// Empty-state drop zone inviting the user to drag files, captures, or folders onto the shelf.
struct ShelfEmptyView: View {
    let isDropTargeted: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: isDropTargeted ? "tray.and.arrow.down.fill" : "tray.and.arrow.down")
                .font(.largeTitle)
                .foregroundStyle(isDropTargeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .scaleEffect(isDropTargeted && !reduceMotion ? 1.08 : 1.0)
                .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: isDropTargeted)
                .accessibilityHidden(true)

            VStack(spacing: 4) {
                Text(isDropTargeted ? "Release to Add" : "Drop Files Here")
                    .font(.headline)
                    .foregroundStyle(.primary)

                Text("Hold files, captures, or folders here, then drag them into any app.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: ShelfLayout.itemCornerRadius)
                    .fill(.tint.opacity(0.1))
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: ShelfLayout.itemCornerRadius)
                .strokeBorder(
                    isDropTargeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator),
                    style: StrokeStyle(lineWidth: isDropTargeted ? 1.5 : 1, dash: [6, 4])
                )
        }
        .padding(ShelfLayout.contentPadding)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            isDropTargeted
                ? "Release to add files to shelf"
                : "Shelf is empty. Drop files, captures, or folders here to hold them."
        )
    }
}
