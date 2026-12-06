import SwiftUI

/// SwiftUI bridge hosting `ShelfMultiDragView` over the styled "Drag All" pill.
struct ShelfMultiDragControl: NSViewRepresentable {
    let accessibilityLabel: String
    let tooltip: String
    let itemsProvider: () -> [(url: URL, image: NSImage)]
    let onDragStateChanged: (Bool) -> Void

    func makeNSView(context: Context) -> ShelfMultiDragView {
        let view = ShelfMultiDragView(frame: .zero)
        view.itemsProvider = itemsProvider
        view.onDragStateChanged = onDragStateChanged
        view.toolTip = tooltip
        view.setAccessibilityLabel(accessibilityLabel)
        return view
    }

    func updateNSView(_ nsView: ShelfMultiDragView, context: Context) {
        nsView.itemsProvider = itemsProvider
        nsView.onDragStateChanged = onDragStateChanged
        nsView.toolTip = tooltip
        nsView.setAccessibilityLabel(accessibilityLabel)
    }
}
