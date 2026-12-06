import AppKit
import SwiftUI

/// Displays a native countdown plate with progress ring centered over the target recording region.
///
/// Clicking the plate or pressing Return starts recording immediately; Esc cancels.
final class RecordingCountdownController {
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
        panel.hasShadow = true
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = hostingView
        panel.orderFrontRegardless()
        panel.makeKey()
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

private final class CountdownPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
