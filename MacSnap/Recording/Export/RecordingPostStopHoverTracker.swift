import AppKit
import SwiftUI

/// Reports the pointer location (top-left origin) while it is over this view, and `nil` when it leaves.
///
/// SwiftUI hover only fires while the app is active; MacSnap is a menu bar app whose floating card sits
/// over other apps, so this uses an `.activeAlways` tracking area. Clicks pass through to the content.
struct RecordingPostStopHoverTracker: NSViewRepresentable {
    let onChange: (CGPoint?) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: TrackingView, context: Context) {
        nsView.onChange = onChange
    }

    final class TrackingView: NSView {
        var onChange: (CGPoint?) -> Void = { _ in }

        override var isFlipped: Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self
            ))
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func mouseEntered(with event: NSEvent) { report(event) }
        override func mouseMoved(with event: NSEvent) { report(event) }
        override func mouseExited(with event: NSEvent) { onChange(nil) }

        private func report(_ event: NSEvent) {
            onChange(convert(event.locationInWindow, from: nil))
        }
    }
}
