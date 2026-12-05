import AppKit
import CoreGraphics
import ScreenCaptureKit

/// Multi-display hover-and-click overlay picker for selecting a single `SCWindow` to record.
final class RecordingWindowPickerController {
    private struct WindowCandidate {
        let windowID: CGWindowID
        let frameAppKit: CGRect
        let label: String
    }

    private var panels: [WindowPickerPanel] = []
    private var views: [WindowPickerView] = []
    private var keyMonitor: Any?
    private var mouseMoveMonitor: Any?
    private var continuation: CheckedContinuation<CGWindowID?, Never>?
    private var candidates: [WindowCandidate] = []
    private var hoveredWindowID: CGWindowID?
    private var didPushCursor = false

    func selectWindow(from windows: [SCWindow], primaryDisplayHeight: Double) async -> CGWindowID? {
        let screens = NSScreen.screens
        guard !screens.isEmpty, !windows.isEmpty else { return nil }

        candidates = windows.map { window in
            let frameAppKit = RecordingCoordinateMapper.appKitRect(
                fromCGRect: window.frame,
                primaryDisplayHeight: primaryDisplayHeight
            )
            let appName = window.owningApplication?.applicationName ?? ""
            let title = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let label: String = if !appName.isEmpty, !title.isEmpty, title != appName {
                "\(appName) — \(title)"
            } else if !appName.isEmpty {
                appName
            } else if !title.isEmpty {
                title
            } else {
                "Window"
            }
            return WindowCandidate(windowID: window.windowID, frameAppKit: frameAppKit, label: label)
        }

        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            presentOverlays(on: screens)
        }
    }

    func cancel() {
        finish(with: nil)
    }

    private func presentOverlays(on screens: [NSScreen]) {
        NSCursor.pointingHand.push()
        didPushCursor = true

        let mouseScreen = RecordingSourceResolver.screenContainingMouse()
        for screen in screens {
            let panel = WindowPickerPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = false
            panel.acceptsMouseMovedEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

            let view = WindowPickerView(
                screen: screen,
                showsHint: screen == mouseScreen,
                onHoverMoved: { [weak self] in
                    self?.updateHover(at: NSEvent.mouseLocation)
                },
                onSelect: { [weak self] in
                    self?.selectWindowAtMouse()
                },
                onCancel: { [weak self] in
                    self?.finish(with: nil)
                }
            )
            panel.contentView = view
            panel.orderFrontRegardless()
            if screen == mouseScreen {
                panel.makeKey()
            }
            panels.append(panel)
            views.append(view)
        }

        updateHover(at: NSEvent.mouseLocation)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.finish(with: nil)
                return nil
            }
            return event
        }
        mouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            self?.updateHover(at: NSEvent.mouseLocation)
        }
    }

    private func updateHover(at mouseLocation: CGPoint) {
        let match = candidates.first { $0.frameAppKit.contains(mouseLocation) }
        let nextID = match?.windowID
        guard nextID != hoveredWindowID else { return }
        hoveredWindowID = nextID

        for view in views {
            view.updateHighlight(globalFrame: match?.frameAppKit, label: match?.label)
        }
    }

    private func selectWindowAtMouse() {
        let mouseLocation = NSEvent.mouseLocation
        let match = candidates.first { $0.frameAppKit.contains(mouseLocation) }
        if let selectedID = match?.windowID {
            finish(with: selectedID)
        }
    }

    private func finish(with windowID: CGWindowID?) {
        guard let continuation else { return }
        self.continuation = nil

        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let mouseMoveMonitor {
            NSEvent.removeMonitor(mouseMoveMonitor)
            self.mouseMoveMonitor = nil
        }
        for panel in panels {
            panel.orderOut(nil)
        }
        panels.removeAll()
        views.removeAll()
        candidates.removeAll()
        hoveredWindowID = nil

        if didPushCursor {
            NSCursor.pop()
            didPushCursor = false
        }

        continuation.resume(returning: windowID)
    }
}

private final class WindowPickerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class WindowPickerView: NSView {
    private let screen: NSScreen
    private let showsHint: Bool
    private let onHoverMoved: () -> Void
    private let onSelect: () -> Void
    private let onCancel: () -> Void

    private var highlightedLocalRect: CGRect?
    private var highlightedLabel: String?

    init(
        screen: NSScreen,
        showsHint: Bool,
        onHoverMoved: @escaping () -> Void,
        onSelect: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.screen = screen
        self.showsHint = showsHint
        self.onHoverMoved = onHoverMoved
        self.onSelect = onSelect
        self.onCancel = onCancel
        super.init(frame: CGRect(origin: .zero, size: screen.frame.size))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    override func mouseMoved(with event: NSEvent) {
        onHoverMoved()
    }

    override func mouseDown(with event: NSEvent) {
        onSelect()
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel()
        } else {
            super.keyDown(with: event)
        }
    }

    func updateHighlight(globalFrame: CGRect?, label: String?) {
        if let globalFrame {
            let local = CGRect(
                x: globalFrame.origin.x - screen.frame.origin.x,
                y: globalFrame.origin.y - screen.frame.origin.y,
                width: globalFrame.width,
                height: globalFrame.height
            ).intersection(bounds)
            highlightedLocalRect = local.isEmpty ? nil : local
            highlightedLabel = local.isEmpty ? nil : label
        } else {
            highlightedLocalRect = nil
            highlightedLabel = nil
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let backdrop = NSBezierPath(rect: bounds)
        if let highlight = highlightedLocalRect {
            backdrop.appendRect(highlight)
            backdrop.windingRule = .evenOdd
        }
        NSColor.black.withAlphaComponent(0.24).setFill()
        backdrop.fill()

        if let highlight = highlightedLocalRect {
            let rounded = NSBezierPath(roundedRect: highlight.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
            NSColor.controlAccentColor.withAlphaComponent(0.14).setFill()
            rounded.fill()

            NSColor.controlAccentColor.withAlphaComponent(0.95).setStroke()
            rounded.lineWidth = 2.5
            rounded.stroke()

            if let label = highlightedLabel {
                drawBadge(label, centeredAt: CGPoint(x: highlight.midX, y: highlight.midY))
            }
        } else if showsHint {
            drawBadge(
                "Click a window to record · Esc to cancel",
                centeredAt: CGPoint(x: bounds.midX, y: bounds.maxY - 64)
            )
        }
    }

    private func drawBadge(_ text: String, centeredAt center: CGPoint) {
        let truncated = text.count > 48 ? "\(text.prefix(47))…" : text
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let textSize = (truncated as NSString).size(withAttributes: attributes)
        let horizontalPadding = 14.0
        let verticalPadding = 8.0
        let size = CGSize(
            width: textSize.width + horizontalPadding * 2,
            height: textSize.height + verticalPadding * 2
        )
        let originX = min(
            max(Double(center.x) - Double(size.width) / 2.0, 12.0),
            Double(bounds.width) - Double(size.width) - 12.0
        )
        let originY = min(
            max(Double(center.y) - Double(size.height) / 2.0, 12.0),
            Double(bounds.height) - Double(size.height) - 12.0
        )

        let rect = CGRect(origin: CGPoint(x: originX, y: originY), size: size)
        let path = NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9)
        NSColor.black.withAlphaComponent(0.78).setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.2).setStroke()
        path.lineWidth = 1
        path.stroke()

        (truncated as NSString).draw(
            at: CGPoint(x: rect.origin.x + horizontalPadding, y: rect.origin.y + verticalPadding),
            withAttributes: attributes
        )
    }
}
