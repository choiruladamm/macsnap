import AppKit
import SwiftUI

/// Presents a click-through outer glow border around the recorded area during area-mode recordings.
///
/// The border never appears in the recording because MacSnap's own process is excluded from
/// ScreenCaptureKit display filters in `RecordingSourceResolver`, and the coordinator only presents
/// this overlay when `RecordingSourceTarget.excludesOwnApplication` is true.
final class RecordingAreaBorderController {
    static let shared = RecordingAreaBorderController()
    static let dimDelay: Duration = .seconds(3)

    private var panel: RecordingAreaBorderPanel?
    private var model: RecordingAreaBorderModel?
    private var dimTask: Task<Void, Never>?

    func show(for target: RecordingSourceTarget) {
        guard target.mode == .area, target.excludesOwnApplication else {
            hide()
            return
        }

        dimTask?.cancel()
        dimTask = nil

        let areaAppKit = target.overlayAnchorRectAppKit.standardized
        let screen = RecordingSourceResolver.screen(for: target.sourceMetadata.displayID)
            ?? NSScreen.screens.first { $0.frame.contains(CGPoint(x: areaAppKit.midX, y: areaAppKit.midY)) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let displayFrame = screen?.frame ?? areaAppKit.insetBy(
            dx: -RecordingAreaBorderGeometry.defaultOutset,
            dy: -RecordingAreaBorderGeometry.defaultOutset
        )

        let panelFrame = RecordingAreaBorderGeometry.panelFrame(
            forAreaAppKit: areaAppKit,
            inDisplayFrame: displayFrame
        )
        let cutoutRect = RecordingAreaBorderGeometry.swiftUICutoutRect(
            forAreaAppKit: areaAppKit,
            inPanelFrame: panelFrame
        )

        let model = self.model ?? RecordingAreaBorderModel(cutoutRect: cutoutRect, isDimmed: false)
        model.cutoutRect = cutoutRect
        model.isDimmed = false
        self.model = model

        let panel = self.panel ?? makePanel(frame: panelFrame, model: model)
        self.panel = panel
        panel.setFrame(panelFrame, display: true)
        panel.orderFrontRegardless()
    }

    /// Schedules dimming from the bright glow to a thin hairline after `dimDelay` (3 s).
    func beginDimmingCountdown() {
        guard model != nil, panel?.isVisible == true else { return }
        dimTask?.cancel()
        let delay = Self.dimDelay
        dimTask = Task { @concurrent [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            await MainActor.run {
                guard let self, self.panel?.isVisible == true else { return }
                self.model?.isDimmed = true
            }
        }
    }

    func hide() {
        dimTask?.cancel()
        dimTask = nil
        model?.isDimmed = false
        panel?.orderOut(nil)
    }

    private func makePanel(frame: CGRect, model: RecordingAreaBorderModel) -> RecordingAreaBorderPanel {
        let hostingView = NSHostingView(rootView: RecordingAreaBorderHostView(model: model))
        hostingView.frame = CGRect(origin: .zero, size: frame.size)
        hostingView.autoresizingMask = [.width, .height]

        let panel = RecordingAreaBorderPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.contentView = hostingView
        return panel
    }
}
