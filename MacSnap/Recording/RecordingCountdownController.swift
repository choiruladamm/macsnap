import AppKit
import SwiftUI

/// Shows the pre-recording countdown. Returns `true` when it ran out or was skipped, `false` when cancelled.
protocol RecordingCountdownRunning: AnyObject {
    func run(seconds: Int, centeredIn targetRectAppKit: CGRect, onTick: @escaping (Int) -> Void) async -> Bool
    func cancel()
}

/// Displays a native countdown plate with progress ring centered over the target recording region.
///
/// Clicking the plate or pressing Return starts recording immediately; Esc cancels.
final class RecordingCountdownController: RecordingCountdownRunning {
    private var panel: CountdownPanel?
    private var keyMonitor: Any?
    private var countdownTask: Task<Bool, Never>?
    private var isCancelled = false
    private var shouldStartNow = false

    func run(
        seconds: Int = 3,
        centeredIn targetRectAppKit: CGRect,
        onTick: @escaping (Int) -> Void
    ) async -> Bool {
        guard seconds > 0 else { return true }

        isCancelled = false
        shouldStartNow = false
        let model = RecordingCountdownModel(remaining: seconds, total: seconds, ringProgress: 1.0)
        showPanel(model: model, centeredIn: targetRectAppKit)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let panel = self.panel, event.window === panel else {
                return event
            }
            switch event.keyCode {
            case 53: // Esc
                self.cancel()
                return nil
            case 36, 76: // Return / Enter
                self.startNow()
                return nil
            default:
                return event
            }
        }

        let task = Task<Bool, Never> { [weak self] in
            let clock = ContinuousClock()
            for remaining in stride(from: seconds, through: 1, by: -1) {
                guard let self else { return false }
                if self.shouldStartNow {
                    return true
                }
                if self.isCancelled || Task.isCancelled {
                    return false
                }
                model.remaining = remaining
                onTick(remaining)

                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    model.ringProgress = Double(remaining) / Double(seconds)
                    do {
                        try await clock.sleep(for: .seconds(1))
                    } catch {
                        return self.shouldStartNow && !self.isCancelled
                    }
                } else {
                    model.ringProgress = 1.0
                    do {
                        try await clock.sleep(for: .milliseconds(16))
                    } catch {
                        return self.shouldStartNow && !self.isCancelled
                    }
                    guard !self.shouldStartNow else { return true }
                    guard !self.isCancelled, !Task.isCancelled else { return false }
                    withAnimation(.linear(duration: 0.984)) {
                        model.ringProgress = 0.0
                    }
                    do {
                        try await clock.sleep(for: .milliseconds(984))
                    } catch {
                        return self.shouldStartNow && !self.isCancelled
                    }
                }
            }
            return !(self?.isCancelled ?? true)
        }
        countdownTask = task
        let completed = await task.value
        cleanup()
        if completed {
            // The window server keeps showing an ordered-out window for a frame or two;
            // without this beat the fading "1" leaked into the first frames of the recording.
            // shortcut: fixed ~6 frames at 60 Hz; wait for a compositor callback if this ever shows up again.
            try? await Task.sleep(for: .milliseconds(100))
        }
        return completed
    }

    func startNow() {
        guard !isCancelled else { return }
        shouldStartNow = true
        countdownTask?.cancel()
    }

    func cancel() {
        isCancelled = true
        shouldStartNow = false
        countdownTask?.cancel()
        cleanup()
    }

    private func showPanel(model: RecordingCountdownModel, centeredIn targetRectAppKit: CGRect) {
        let hostingView = NSHostingView(rootView: RecordingCountdownHostView(
            model: model,
            onStartNow: { [weak self] in
                self?.startNow()
            }
        ))
        hostingView.sizingOptions = [.minSize, .maxSize]
        hostingView.layoutSubtreeIfNeeded()
        let panelSize = hostingView.fittingSize

        let targetCenter = CGPoint(x: targetRectAppKit.midX, y: targetRectAppKit.midY)
        let containingScreen = NSScreen.screens.first { $0.frame.contains(targetCenter) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let bounds = containingScreen?.visibleFrame ?? targetRectAppKit

        let originX = min(
            max(Double(targetCenter.x) - Double(panelSize.width) / 2.0, Double(bounds.minX) + 16.0),
            max(Double(bounds.minX) + 16.0, Double(bounds.maxX) - Double(panelSize.width) - 16.0)
        )
        let originY = min(
            max(Double(targetCenter.y) - Double(panelSize.height) / 2.0, Double(bounds.minY) + 16.0),
            max(Double(bounds.minY) + 16.0, Double(bounds.maxY) - Double(panelSize.height) - 16.0)
        )

        let frame = CGRect(origin: CGPoint(x: originX.rounded(), y: originY.rounded()), size: panelSize)
        let panel = CountdownPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // No window shadow: AppKit traces it from the disc + pill alpha and draws a dark ring that sits
        // lower and wider than the glass disc. The glass surfaces carry their own depth.
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.centerAnchor = targetCenter
        panel.anchorBounds = bounds.insetBy(dx: 16, dy: 16)
        panel.contentView = hostingView
        panel.onKeyChange = { isKey in
            model.isKeyboardFocused = isKey
        }
        panel.setFrame(panel.frame, display: false)
        panel.orderFrontRegardless()
        panel.makeKeyNowAndAfterMenuTracking()
        self.panel = panel
    }

    private func cleanup() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        panel?.orderOut(nil)
        panel = nil
        countdownTask = nil
    }
}

final class CountdownPanel: NSPanel {
    /// Point the countdown stays centred on, and the area it must stay inside. The panel is created
    /// before SwiftUI reports its real size; AppKit would otherwise grow it from the top-left, off centre.
    var centerAnchor: CGPoint?
    var anchorBounds: CGRect?
    /// Called when the panel gains or loses key status, so the hint only promises Return/Esc while they work.
    var onKeyChange: ((Bool) -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func becomeKey() {
        super.becomeKey()
        onKeyChange?(true)
    }

    override func resignKey() {
        super.resignKey()
        onKeyChange?(false)
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        guard let centerAnchor else {
            super.setFrame(frameRect, display: flag)
            return
        }
        let origin = Self.centeredOrigin(size: frameRect.size, center: centerAnchor, bounds: anchorBounds)
        super.setFrame(NSRect(origin: origin, size: frameRect.size), display: flag)
    }

    /// Origin that centres `size` on `center`, clamped so the panel stays inside `bounds`.
    nonisolated static func centeredOrigin(size: CGSize, center: CGPoint, bounds: CGRect?) -> CGPoint {
        var x = Double(center.x) - Double(size.width) / 2.0
        var y = Double(center.y) - Double(size.height) / 2.0
        if let bounds {
            x = min(max(x, Double(bounds.minX)), max(Double(bounds.minX), Double(bounds.maxX) - Double(size.width)))
            y = min(max(y, Double(bounds.minY)), max(Double(bounds.minY), Double(bounds.maxY) - Double(size.height)))
        }
        return CGPoint(x: x.rounded(), y: y.rounded())
    }
}
