import AppKit
import CoreGraphics
import ScreenCaptureKit
import SwiftUI

/// Multi-display hover-and-keyboard overlay picker for selecting a single `SCWindow` to record.
///
/// Dims everything except the highlighted window, shows an app icon + title badge, and supports
/// Tab / Shift-Tab front-to-back window cycling plus Space / Return selection and Esc cancel.
final class RecordingWindowPickerController {
    private struct WindowCandidate {
        let windowID: CGWindowID
        let frameAppKit: CGRect
        let appName: String
        let windowTitle: String?
        let appIcon: NSImage?
    }

    private var panels: [WindowPickerPanel] = []
    private var views: [WindowPickerView] = []
    private var keyMonitor: Any?
    private var mouseMoveMonitor: Any?
    private var continuation: CheckedContinuation<CGWindowID?, Never>?
    private var candidates: [WindowCandidate] = []
    private var highlightedWindowID: CGWindowID?
    private var lastMouseLocation: CGPoint?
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
            let cleanedTitle = window.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (cleanedTitle?.isEmpty == false) ? cleanedTitle : nil
            let icon = window.owningApplication.flatMap { NSRunningApplication(processIdentifier: $0.processID)?.icon }
            return WindowCandidate(
                windowID: window.windowID,
                frameAppKit: frameAppKit,
                appName: appName,
                windowTitle: title,
                appIcon: icon
            )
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
                    self?.handleMouseMoved(to: NSEvent.mouseLocation)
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

        let initialLocation = NSEvent.mouseLocation
        lastMouseLocation = initialLocation
        if let hovered = candidates.first(where: { $0.frameAppKit.contains(initialLocation) }) {
            setHighlightedWindow(hovered.windowID)
        } else {
            setHighlightedWindow(candidates.first?.windowID)
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKeyDown(event) ?? event
        }
        mouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            self?.handleMouseMoved(to: NSEvent.mouseLocation)
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard let eventWindow = event.window,
              panels.contains(where: { $0 === eventWindow }) else {
            return event
        }
        switch event.keyCode {
        case 53: // Esc
            finish(with: nil)
            return nil
        case 48: // Tab / Shift-Tab
            let reverse = event.modifierFlags.contains(.shift)
            let nextID = RecordingWindowPickerCycle.nextWindowID(
                in: candidates.map(\.windowID),
                current: highlightedWindowID,
                reverse: reverse
            )
            setHighlightedWindow(nextID)
            return nil
        case 36, 76, 49: // Return / Enter / Space
            if let highlightedWindowID {
                finish(with: highlightedWindowID)
                return nil
            }
            return event
        default:
            return event
        }
    }

    private func handleMouseMoved(to mouseLocation: CGPoint) {
        if let previous = lastMouseLocation {
            let dx = Double(mouseLocation.x - previous.x)
            let dy = Double(mouseLocation.y - previous.y)
            guard hypot(dx, dy) >= 2.0 else { return }
        }
        lastMouseLocation = mouseLocation
        let match = candidates.first { $0.frameAppKit.contains(mouseLocation) }
        setHighlightedWindow(match?.windowID)
    }

    private func setHighlightedWindow(_ windowID: CGWindowID?) {
        guard windowID != highlightedWindowID else { return }
        highlightedWindowID = windowID
        let match = windowID.flatMap { id in candidates.first { $0.windowID == id } }

        for view in views {
            view.updateHighlight(
                globalFrame: match?.frameAppKit,
                appName: match?.appName,
                windowTitle: match?.windowTitle,
                appIcon: match?.appIcon
            )
        }
    }

    private func selectWindowAtMouse() {
        let mouseLocation = NSEvent.mouseLocation
        let match = candidates.first { $0.frameAppKit.contains(mouseLocation) }
        if let selectedID = match?.windowID ?? highlightedWindowID {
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
        highlightedWindowID = nil
        lastMouseLocation = nil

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
    private var badgeHost: NSHostingView<RecordingWindowPickerBadgeView>?
    private var hintHost: NSHostingView<RecordingWindowPickerHintView>?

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

        if showsHint {
            let hint = NSHostingView(rootView: RecordingWindowPickerHintView())
            hint.sizingOptions = [.intrinsicContentSize]
            hint.translatesAutoresizingMaskIntoConstraints = true
            hint.autoresizingMask = []
            let size = hint.intrinsicContentSize.width > 0 ? hint.intrinsicContentSize : hint.fittingSize
            let x = (Double(bounds.midX) - Double(size.width) * 0.5).rounded()
            let y = 32.0
            hint.frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
            addSubview(hint)
            hintHost = hint
        }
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
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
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

    func updateHighlight(
        globalFrame: CGRect?,
        appName: String?,
        windowTitle: String?,
        appIcon: NSImage?
    ) {
        if let globalFrame {
            let local = CGRect(
                x: globalFrame.origin.x - screen.frame.origin.x,
                y: globalFrame.origin.y - screen.frame.origin.y,
                width: globalFrame.width,
                height: globalFrame.height
            ).intersection(bounds)
            highlightedLocalRect = local.isEmpty ? nil : local
        } else {
            highlightedLocalRect = nil
        }

        if let highlight = highlightedLocalRect, let appName {
            let badgeView = RecordingWindowPickerBadgeView(
                appName: appName,
                windowTitle: windowTitle,
                appIcon: appIcon
            )
            let host = badgeHost ?? {
                let created = NSHostingView(rootView: badgeView)
                created.sizingOptions = [.intrinsicContentSize]
                created.translatesAutoresizingMaskIntoConstraints = true
                created.autoresizingMask = []
                addSubview(created)
                badgeHost = created
                return created
            }()
            host.rootView = badgeView
            let size = host.intrinsicContentSize.width > 0 ? host.intrinsicContentSize : host.fittingSize
            let originX = min(
                max(Double(highlight.midX) - Double(size.width) * 0.5, 16.0),
                max(16.0, Double(bounds.width) - Double(size.width) - 16.0)
            )
            let minBottomY = showsHint ? 84.0 : 16.0
            let originY = min(
                max(Double(highlight.midY) - Double(size.height) * 0.5, minBottomY),
                max(minBottomY, Double(bounds.height) - Double(size.height) - 16.0)
            )
            host.frame = CGRect(origin: CGPoint(x: originX.rounded(), y: originY.rounded()), size: size)
            host.isHidden = false
        } else {
            badgeHost?.isHidden = true
        }

        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast

        let backdrop = NSBezierPath(rect: bounds)
        if let highlight = highlightedLocalRect {
            backdrop.append(NSBezierPath(roundedRect: highlight, xRadius: 10, yRadius: 10))
            backdrop.windingRule = .evenOdd
        }
        NSColor.black.withAlphaComponent(reduceTransparency ? 0.56 : 0.45).setFill()
        backdrop.fill()

        if let highlight = highlightedLocalRect {
            let borderWidth: CGFloat = increaseContrast ? 3.5 : 2.5
            let rounded = NSBezierPath(
                roundedRect: highlight.insetBy(dx: borderWidth * 0.5, dy: borderWidth * 0.5),
                xRadius: 10,
                yRadius: 10
            )
            NSColor.controlAccentColor.withAlphaComponent(0.95).setStroke()
            rounded.lineWidth = borderWidth
            rounded.stroke()
        }
    }
}
