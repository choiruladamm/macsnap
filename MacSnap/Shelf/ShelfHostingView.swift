import SwiftUI

/// `NSHostingView` subclass that accepts first mouse so clicks and drags inside a
/// non-activating floating `NSPanel` trigger immediately without activating MacSnap.
final class ShelfHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}
