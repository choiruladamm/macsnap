import SwiftUI

/// Attaches single-file `URL` drag-out support to a shelf row when the backing file exists on disk.
struct ShelfItemDraggableModifier: ViewModifier {
    let item: ShelfItem
    let thumbnail: NSImage?

    func body(content: Content) -> some View {
        if item.isMissing {
            content
        } else {
            content.draggable(item.url) {
                HStack(spacing: 8) {
                    if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 28, height: 28)
                            .clipShape(.rect(cornerRadius: 5))
                    } else {
                        Image(systemName: item.isDirectory ? "folder" : "doc")
                            .frame(width: 24, height: 24)
                    }

                    Text(item.fileName)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: .rect(cornerRadius: 8))
            }
        }
    }
}
