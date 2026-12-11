import AppKit
import CoreGraphics

/// Multi-display fullscreen overlay for selecting and adjusting a rectangular screen recording area.
///
/// After the initial drag, the selection stays editable with 8 resize handles, drag-to-move,
/// arrow-key nudging, aspect presets, editable pixel size field, and "Use Last Area" per display.
/// Recording starts only on Record, Return, or double-click inside the selection.
final class RecordingAreaOverlayController {
    struct Selection {
        let rectAppKit: CGRect
        let screen: NSScreen
    }

    private struct ScreenOverlay {
        let screen: NSScreen
        let displayID: CGDirectDisplayID?
        let panel: AreaOverlayPanel
        let canvas: RecordingAreaCanvasView
    }

    private var overlays: [ScreenOverlay] = []
    private var activeScreenIndex: Int?
    private var keyMonitor: Any?
    private var continuation: CheckedContinuation<Selection?, Never>?

    func selectArea() async -> Selection? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }

        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            presentOverlays(on: screens)
        }
    }

    func cancel() {
        finish(with: nil)
    }

    private func presentOverlays(on screens: [NSScreen]) {
        let mouseScreen = RecordingSourceResolver.screenContainingMouse()
        for (index, screen) in screens.enumerated() {
            let panel = AreaOverlayPanel(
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

            let displayID = RecordingSourceResolver.displayID(for: screen)
            let localBounds = CGRect(origin: .zero, size: screen.frame.size)
            let hasLastArea = displayID.map { RecordingAreaMemory.hasSavedArea(for: $0) } ?? false

            let canvas = RecordingAreaCanvasView(
                frame: localBounds,
                scaleFactor: Double(screen.backingScaleFactor),
                showsHint: screen == mouseScreen,
                hasLastArea: hasLastArea,
                visibleBounds: screen.visibleFrame.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY),
                onBeginInteraction: { [weak self] in
                    self?.activateScreen(at: index)
                },
                onUseLastAreaRequest: {
                    guard let displayID else { return nil }
                    return RecordingAreaMemory.load(for: displayID, clampedTo: localBounds)
                },
                onConfirm: { [weak self] localRect in
                    if let displayID {
                        RecordingAreaMemory.save(localRect, for: displayID)
                    }
                    let globalAppKitRect = CGRect(
                        x: screen.frame.origin.x + localRect.origin.x,
                        y: screen.frame.origin.y + localRect.origin.y,
                        width: localRect.width,
                        height: localRect.height
                    )
                    self?.finish(with: Selection(rectAppKit: globalAppKitRect, screen: screen))
                },
                onCancel: { [weak self] in
                    self?.finish(with: nil)
                }
            )

            panel.contentView = canvas
            panel.orderFrontRegardless()
            if screen == mouseScreen {
                panel.makeKey()
                activeScreenIndex = index
            }
            overlays.append(ScreenOverlay(screen: screen, displayID: displayID, panel: panel, canvas: canvas))
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKeyDown(event) ?? event
        }
    }

    private func activateScreen(at index: Int) {
        guard overlays.indices.contains(index) else { return }
        if activeScreenIndex != index {
            for (otherIndex, overlay) in overlays.enumerated() where otherIndex != index {
                overlay.canvas.clearSelection()
            }
            activeScreenIndex = index
        }
        overlays[index].panel.makeKey()
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard let eventWindow = event.window,
              overlays.contains(where: { $0.panel === eventWindow }) else {
            return event
        }
        let activeCanvas = activeOverlay?.canvas

        // Never swallow typing while the size TextField has focus.
        if let activeCanvas, activeCanvas.isEditingSizeField {
            if event.keyCode == 53 { // Esc exits text edit first.
                activeCanvas.cancelSizeFieldEditing()
                return nil
            }
            return event
        }

        switch event.keyCode {
        case 53: // Esc
            finish(with: nil)
            return nil
        case 36, 76: // Return / keypad Enter
            if let activeCanvas, activeCanvas.hasSelection {
                activeCanvas.confirmCurrentSelection()
                return nil
            }
            return event
        case 123, 124, 125, 126: // Left, Right, Down, Up
            guard let activeCanvas, activeCanvas.hasSelection else { return event }
            let step = event.modifierFlags.contains(.shift)
                ? RecordingAreaGeometry.shiftArrowNudgeStep
                : RecordingAreaGeometry.arrowNudgeStep
            switch event.keyCode {
            case 123: activeCanvas.nudgeSelection(dx: -step, dy: 0)
            case 124: activeCanvas.nudgeSelection(dx: step, dy: 0)
            case 125: activeCanvas.nudgeSelection(dx: 0, dy: -step)
            case 126: activeCanvas.nudgeSelection(dx: 0, dy: step)
            default: break
            }
            return nil
        default:
            return event
        }
    }

    private var activeOverlay: ScreenOverlay? {
        if let activeScreenIndex, overlays.indices.contains(activeScreenIndex) {
            return overlays[activeScreenIndex]
        }
        return overlays.first { $0.canvas.hasSelection } ?? overlays.first
    }

    private func finish(with selection: Selection?) {
        guard let continuation else { return }
        self.continuation = nil

        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        for overlay in overlays {
            overlay.panel.orderOut(nil)
        }
        overlays.removeAll()
        activeScreenIndex = nil
        NSCursor.arrow.set()

        continuation.resume(returning: selection)
    }
}

private final class AreaOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
