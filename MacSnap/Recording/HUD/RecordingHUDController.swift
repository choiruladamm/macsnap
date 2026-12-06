import AppKit
import SwiftUI

/// Shows the floating recording HUD while a recording is starting, running or paused.
///
/// The HUD never appears in the video: `RecordingSourceResolver` excludes MacSnap's own app from
/// screen and area filters, window recordings capture a single window, and the coordinator only
/// presents the HUD when `RecordingSourceTarget.excludesOwnApplication` confirms it.
final class RecordingHUDController {
    enum ShortcutAction {
        case stop
        case toggleControls
    }

    static let shared = RecordingHUDController()

    private nonisolated static let edgeInset = 12.0
    private nonisolated static let areaGap = 10.0
    private static let positionKeyPrefix = "recordingHUDPosition."

    /// Returns the current hotkey text (e.g. "⌥⇧X") for tooltips; set by `Hotkeys`.
    var shortcutHint: (ShortcutAction) -> String? = { _ in nil }

    private var panel: RecordingHUDPanel?
    private var displayID: CGDirectDisplayID?
    private var isPositioning = false
    private var moveObservation: (any NSObjectProtocol)?
    private var resizeObservation: (any NSObjectProtocol)?
    /// Horizontal centre to keep when the HUD's width changes (e.g. the timer gains a digit).
    private var anchorMidX: CGFloat?

    func show(for target: RecordingSourceTarget) {
        let panel = panel ?? makePanel()
        self.panel = panel
        let screen = Self.screen(containing: target.overlayAnchorRectAppKit)
        displayID = screen.flatMap(Self.displayID(for:))
        if let screen {
            let size = panel.contentView?.fittingSize ?? panel.frame.size
            let saved = displayID.flatMap(Self.savedOffset(for:))
            isPositioning = true
            panel.setFrameOrigin(Self.origin(
                panelSize: size,
                mode: target.mode,
                sourceRect: target.overlayAnchorRectAppKit,
                visibleFrame: screen.visibleFrame,
                savedOffset: saved
            ))
            anchorMidX = panel.frame.midX
            isPositioning = false
        }
        if !panel.isVisible {
            panel.alphaValue = 0
        }
        panel.orderFrontRegardless()
        Self.fade(panel, to: 1)
    }

    func hide() {
        guard let panel, panel.isVisible else { return }
        Self.fade(panel, to: 0) {
            // A show() during the fade wins.
            if panel.alphaValue == 0 {
                panel.orderOut(nil)
            }
        }
    }

    /// Default HUD placement. Area recordings sit just outside the selected area (above, else below);
    /// screen and window recordings use the remembered spot on that display, else top center below
    /// the menu bar. Always clamped inside `visibleFrame`.
    nonisolated static func origin(
        panelSize: CGSize,
        mode: RecordingSourceMode,
        sourceRect: CGRect,
        visibleFrame: CGRect,
        savedOffset: CGPoint?
    ) -> CGPoint {
        var origin: CGPoint
        if mode == .area {
            let x = sourceRect.midX - panelSize.width / 2
            if sourceRect.maxY + areaGap + panelSize.height <= visibleFrame.maxY - edgeInset {
                origin = CGPoint(x: x, y: sourceRect.maxY + areaGap)
            } else if sourceRect.minY - areaGap - panelSize.height >= visibleFrame.minY + edgeInset {
                origin = CGPoint(x: x, y: sourceRect.minY - areaGap - panelSize.height)
            } else {
                origin = CGPoint(x: x, y: visibleFrame.maxY - edgeInset - panelSize.height)
            }
        } else if let savedOffset {
            origin = CGPoint(x: visibleFrame.minX + savedOffset.x, y: visibleFrame.minY + savedOffset.y)
        } else {
            origin = CGPoint(
                x: visibleFrame.midX - panelSize.width / 2,
                y: visibleFrame.maxY - edgeInset - panelSize.height
            )
        }
        origin.x = min(max(origin.x, visibleFrame.minX + edgeInset), visibleFrame.maxX - edgeInset - panelSize.width)
        origin.y = min(max(origin.y, visibleFrame.minY + edgeInset), visibleFrame.maxY - edgeInset - panelSize.height)
        return origin
    }

    private func makePanel() -> RecordingHUDPanel {
        let hostingView = NSHostingView(rootView: RecordingHUDHostView(
            coordinator: RecordingCoordinator.shared,
            shortcutHint: { [weak self] action in self?.shortcutHint(action) }
        ))
        hostingView.sizingOptions = [.minSize, .maxSize]
        let panel = RecordingHUDPanel(
            contentRect: CGRect(origin: .zero, size: hostingView.fittingSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.setAccessibilityLabel("Recording controls")
        panel.contentView = hostingView
        moveObservation = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveCurrentPosition() }
        }
        resizeObservation = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.keepHorizontalCentre() }
        }
        return panel
    }

    private func keepHorizontalCentre() {
        guard !isPositioning, let panel, let anchorMidX else { return }
        var x = (anchorMidX - panel.frame.width / 2).rounded()
        var y = panel.frame.minY
        if let screen = displayID.flatMap({ id in NSScreen.screens.first { Self.displayID(for: $0) == id } })
            ?? Self.screen(containing: panel.frame) {
            let visible = screen.visibleFrame
            x = min(max(x, visible.minX + Self.edgeInset), visible.maxX - Self.edgeInset - panel.frame.width)
            y = min(max(y, visible.minY + Self.edgeInset), visible.maxY - Self.edgeInset - panel.frame.height)
        }
        guard abs(panel.frame.minX - x) >= 0.5 || abs(panel.frame.minY - y) >= 0.5 else { return }
        isPositioning = true
        panel.setFrameOrigin(CGPoint(x: x, y: y))
        isPositioning = false
    }

    /// Remembers where the user dragged the HUD, per display, relative to that display's visible frame.
    private func saveCurrentPosition() {
        guard !isPositioning, let panel else { return }
        anchorMidX = panel.frame.midX
        guard let displayID,
              let screen = NSScreen.screens.first(where: { Self.displayID(for: $0) == displayID }) else { return }
        let offset = [
            Double(panel.frame.minX - screen.visibleFrame.minX),
            Double(panel.frame.minY - screen.visibleFrame.minY),
        ]
        UserDefaults.standard.set(offset, forKey: Self.positionKeyPrefix + String(displayID))
    }

    private static func savedOffset(for displayID: CGDirectDisplayID) -> CGPoint? {
        guard let values = UserDefaults.standard.array(forKey: positionKeyPrefix + String(displayID)) as? [Double],
              values.count == 2 else { return nil }
        return CGPoint(x: values[0], y: values[1])
    }

    private static func screen(containing rect: CGRect) -> NSScreen? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    /// Short fade; instant when Reduce Motion is on.
    private static func fade(_ panel: NSPanel, to alpha: CGFloat, completion: (@MainActor @Sendable () -> Void)? = nil) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            panel.alphaValue = alpha
            completion?()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = alpha
        } completionHandler: {
            MainActor.assumeIsolated { completion?() }
        }
    }
}
