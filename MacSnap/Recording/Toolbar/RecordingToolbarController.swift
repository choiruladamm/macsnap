import AppKit
import SwiftUI

/// Presents the floating non-activating recording start toolbar at the bottom center of the active screen.
final class RecordingToolbarController {
    static let shared = RecordingToolbarController()

    private nonisolated static let bottomOffset = 28.0
    private nonisolated static let edgeInset = 12.0

    private var panel: RecordingToolbarPanel?
    private let meter = RecordingMicLevelMeter()
    private lazy var sessionModel = RecordingToolbarSessionModel(
        meterUpdater: { [weak meter] isEnabled, deviceID, isAuthorized in
            meter?.update(isEnabled: isEnabled, deviceID: deviceID, isAuthorized: isAuthorized)
        },
        meterStopper: { [weak meter] in
            meter?.stop()
        }
    )
    private var keyMonitor: Any?
    private var resizeObservation: (any NSObjectProtocol)?
    private var moveObservation: (any NSObjectProtocol)?
    private var onStartRecording: ((RecordingSourceMode) -> Void)?
    private var isPositioning = false
    /// Horizontal center and bottom edge the panel keeps when SwiftUI resizes it.
    /// AppKit keeps the top-left corner on resize, which would push a growing panel off the bottom of the screen.
    private var anchorMidX: CGFloat?
    private var anchorMinY: CGFloat?

    var isVisible: Bool {
        panel?.isVisible == true
    }

    func show(onRecord: @escaping (RecordingSourceMode) -> Void) {
        onStartRecording = onRecord
        let panel = panel ?? makePanel()
        self.panel = panel

        // Always refresh mic permission, device list, and meter on every open (including panel reuse).
        sessionModel.didPresent(
            isMicrophoneEnabled: AppPreferences.recordMicrophone,
            selectedDeviceID: AppPreferences.recordMicrophoneDeviceID
        )

        if let screen = RecordingSourceResolver.screenContainingMouse() {
            panel.contentView?.layoutSubtreeIfNeeded()
            let size = panel.contentView?.fittingSize ?? panel.frame.size
            isPositioning = true
            let origin = Self.origin(panelSize: size, visibleFrame: screen.visibleFrame)
            panel.setFrame(CGRect(origin: origin, size: size), display: true)
            anchorMidX = panel.frame.midX
            anchorMinY = panel.frame.minY
            isPositioning = false
        }

        installKeyMonitor()
        if !panel.isVisible {
            panel.alphaValue = 0
        }
        panel.orderFrontRegardless()
        panel.makeKeyNowAndAfterMenuTracking()
        Self.fade(panel, to: 1)
    }

    func hide() {
        removeKeyMonitor()
        sessionModel.didDismiss()
        guard let panel, panel.isVisible else { return }
        Self.fade(panel, to: 0) {
            if panel.alphaValue == 0 {
                panel.orderOut(nil)
            }
        }
    }

    func hideImmediately() {
        removeKeyMonitor()
        sessionModel.didDismiss()
        panel?.orderOut(nil)
    }

    /// Key events are only intercepted when the toolbar is visible AND the event targets the toolbar panel,
    /// preventing Return/Esc pressed in other windows (e.g. Settings or Library) from triggering recording.
    nonisolated static func shouldInterceptKeyEvent(
        isVisible: Bool,
        eventWindowID: ObjectIdentifier?,
        panelID: ObjectIdentifier?
    ) -> Bool {
        guard isVisible, let eventWindowID, let panelID else { return false }
        return eventWindowID == panelID
    }

    /// Bottom-center placement on `visibleFrame`, clamped inside safe edges.
    nonisolated static func origin(panelSize: CGSize, visibleFrame: CGRect) -> CGPoint {
        let preferredX = Double(visibleFrame.midX) - Double(panelSize.width) * 0.5
        let preferredY = Double(visibleFrame.minY) + bottomOffset
        let minX = Double(visibleFrame.minX) + edgeInset
        let maxX = max(minX, Double(visibleFrame.maxX) - edgeInset - Double(panelSize.width))
        let minY = Double(visibleFrame.minY) + edgeInset
        let maxY = max(minY, Double(visibleFrame.maxY) - edgeInset - Double(panelSize.height))
        return CGPoint(
            x: min(max(preferredX, minX), maxX).rounded(),
            y: min(max(preferredY, minY), maxY).rounded()
        )
    }

    private func makePanel() -> RecordingToolbarPanel {
        let hostingView = NSHostingView(rootView: RecordingToolbarHostView(
            meter: meter,
            sessionModel: sessionModel,
            onRecord: { [weak self] mode in
                self?.triggerRecord(mode: mode)
            },
            onClose: { [weak self] in
                self?.hide()
            }
        ))
        hostingView.sizingOptions = [.minSize, .maxSize]

        let panel = RecordingToolbarPanel(
            contentRect: CGRect(origin: .zero, size: hostingView.fittingSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.setAccessibilityLabel("Recording toolbar")
        panel.contentView = hostingView
        panel.onKeyChange = { [weak self] isKey in
            self?.sessionModel.isPanelKey = isKey
        }

        resizeObservation = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.keepAnchored() }
        }
        moveObservation = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.adoptUserMove() }
        }
        return panel
    }

    private func keepAnchored() {
        guard !isPositioning, let panel, let anchorMidX, let anchorMinY else { return }
        let origin = Self.anchoredOrigin(
            panelSize: panel.frame.size,
            anchorMidX: anchorMidX,
            anchorMinY: anchorMinY,
            visibleFrame: panel.screen?.visibleFrame
        )
        guard abs(panel.frame.minX - origin.x) >= 0.5 || abs(panel.frame.minY - origin.y) >= 0.5 else { return }
        isPositioning = true
        panel.setFrameOrigin(origin)
        isPositioning = false
    }

    /// A drag by the user becomes the new anchor, so later resizes don't snap the panel back.
    private func adoptUserMove() {
        guard !isPositioning, let panel else { return }
        anchorMidX = panel.frame.midX
        anchorMinY = panel.frame.minY
    }

    /// Keeps the bottom edge and horizontal center fixed, clamped so the whole panel stays on screen.
    nonisolated static func anchoredOrigin(
        panelSize: CGSize,
        anchorMidX: CGFloat,
        anchorMinY: CGFloat,
        visibleFrame: CGRect?
    ) -> CGPoint {
        var x = Double(anchorMidX) - Double(panelSize.width) * 0.5
        var y = Double(anchorMinY)
        if let visibleFrame {
            let minX = Double(visibleFrame.minX) + edgeInset
            let maxX = max(minX, Double(visibleFrame.maxX) - edgeInset - Double(panelSize.width))
            let minY = Double(visibleFrame.minY) + edgeInset
            let maxY = max(minY, Double(visibleFrame.maxY) - edgeInset - Double(panelSize.height))
            x = min(max(x, minX), maxX)
            y = min(max(y, minY), maxY)
        }
        return CGPoint(x: x.rounded(), y: y.rounded())
    }

    private func triggerRecord(mode: RecordingSourceMode) {
        sessionModel.refreshDiskSpace()
        if sessionModel.diskSpaceStatus.shouldStopRecording {
            NSSound.beep()
            return
        }
        let handler = onStartRecording
        hideImmediately()
        handler?(mode)
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  Self.shouldInterceptKeyEvent(
                    isVisible: self.isVisible,
                    eventWindowID: event.window.map(ObjectIdentifier.init),
                    panelID: self.panel.map(ObjectIdentifier.init)
                  ) else {
                return event
            }
            switch event.keyCode {
            case 53: // Esc
                self.hide()
                return nil
            case 36, 76: // Return / Enter
                let mode = AppPreferences.recordingToolbarMode
                self.triggerRecord(mode: mode)
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private static func fade(_ panel: NSPanel, to alpha: CGFloat, completion: (@MainActor @Sendable () -> Void)? = nil) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            panel.alphaValue = alpha
            completion?()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = alpha
        } completionHandler: {
            MainActor.assumeIsolated { completion?() }
        }
    }
}
