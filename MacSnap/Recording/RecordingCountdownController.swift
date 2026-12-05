import Observation
import SwiftUI

/// Displays a floating frosted 3-2-1 countdown badge centered over the target recording region.
final class RecordingCountdownController {
    private static let panelSize = CGSize(width: 148, height: 148)

    private var panel: CountdownPanel?
    private var keyMonitor: Any?
    private var countdownTask: Task<Bool, Never>?
    private var isCancelled = false

    func run(
        seconds: Int = 3,
        centeredIn targetRectAppKit: CGRect,
        onTick: @escaping (Int) -> Void
    ) async -> Bool {
        guard seconds > 0 else { return true }

        isCancelled = false
        let model = RecordingCountdownModel(remaining: seconds)
        showPanel(model: model, centeredIn: targetRectAppKit)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.cancel()
                return nil
            }
            return event
        }

        let task = Task<Bool, Never> { [weak self] in
            let clock = ContinuousClock()
            for remaining in stride(from: seconds, through: 1, by: -1) {
                guard let self, !self.isCancelled, !Task.isCancelled else {
                    return false
                }
                model.remaining = remaining
                onTick(remaining)
                do {
                    try await clock.sleep(for: .seconds(1))
                } catch {
                    return false
                }
            }
            return !(self?.isCancelled ?? true)
        }
        countdownTask = task
        let completed = await task.value
        cleanup()
        return completed
    }

    func cancel() {
        isCancelled = true
        countdownTask?.cancel()
        cleanup()
    }

    private func showPanel(model: RecordingCountdownModel, centeredIn targetRectAppKit: CGRect) {
        let targetCenter = CGPoint(x: targetRectAppKit.midX, y: targetRectAppKit.midY)
        let containingScreen = NSScreen.screens.first { $0.frame.contains(targetCenter) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let bounds = containingScreen?.visibleFrame ?? targetRectAppKit

        let originX = min(
            max(Double(targetCenter.x) - Double(Self.panelSize.width) / 2.0, Double(bounds.minX) + 16.0),
            Double(bounds.maxX) - Double(Self.panelSize.width) - 16.0
        )
        let originY = min(
            max(Double(targetCenter.y) - Double(Self.panelSize.height) / 2.0, Double(bounds.minY) + 16.0),
            Double(bounds.maxY) - Double(Self.panelSize.height) - 16.0
        )

        let frame = CGRect(origin: CGPoint(x: originX, y: originY), size: Self.panelSize)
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
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = NSHostingView(rootView: CountdownBadgeView(model: model))
        panel.orderFrontRegardless()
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

@Observable
private final class RecordingCountdownModel {
    var remaining: Int

    init(remaining: Int) {
        self.remaining = remaining
    }
}

private struct CountdownBadgeView: View {
    let model: RecordingCountdownModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 6) {
            Text(model.remaining, format: .number)
                .font(.system(size: 56, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(reduceMotion ? .identity : .numericText())

            Text("Esc to cancel")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(width: 132, height: 132)
        .background(.ultraThinMaterial, in: .circle)
        .overlay {
            Circle()
                .strokeBorder(.separator, lineWidth: 1)
        }
        .padding(8)
    }
}

private final class CountdownPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
