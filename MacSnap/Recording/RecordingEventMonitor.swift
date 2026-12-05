import AppKit
import CoreGraphics
import Foundation

/// Captures ~60 Hz cursor positions, mouse clicks, scroll events, optional key-down timing,
/// and live window geometry updates into a `RecordingEventLogWriter`.
///
/// Privacy: key-down monitoring is strictly optional (only enabled if Input Monitoring or Accessibility
/// is already granted, never prompting automatically) and records ONLY timestamps — never characters or key codes.
final class RecordingEventMonitor {
    private static let cursorSampleInterval: Duration = .microseconds(16_667)
    private static let windowGeometryPollStride = 6

    private var mapper: RecordingCoordinateMapper
    private let writer: RecordingEventLogWriter
    private let trackedWindowID: CGWindowID?
    private let displayBoundsCG: CGRect
    private let scaleFactor: Double

    private(set) var keyTimingEnabled = false

    private var samplingTask: Task<Void, Never>?
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var isRunning = false

    init(
        mapper: RecordingCoordinateMapper,
        writer: RecordingEventLogWriter,
        trackedWindowID: CGWindowID?,
        displayBoundsCG: CGRect,
        scaleFactor: Double
    ) {
        self.mapper = mapper
        self.writer = writer
        self.trackedWindowID = trackedWindowID
        self.displayBoundsCG = displayBoundsCG
        self.scaleFactor = scaleFactor
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true

        sampleCurrentCursor()
        installMouseMonitors()
        installOptionalKeyTimingMonitors()

        samplingTask = Task { [weak self] in
            let clock = ContinuousClock()
            var nextTick = clock.now + Self.cursorSampleInterval
            var tickCount = 0

            while !Task.isCancelled {
                do {
                    try await clock.sleep(until: nextTick)
                } catch {
                    break
                }
                guard let self, self.isRunning else { break }

                tickCount += 1
                if tickCount.isMultiple(of: Self.windowGeometryPollStride) {
                    self.refreshWindowGeometryIfNeeded()
                }
                self.sampleCurrentCursor()

                let now = clock.now
                nextTick = nextTick + Self.cursorSampleInterval
                if nextTick < now {
                    nextTick = now + Self.cursorSampleInterval
                }
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false

        samplingTask?.cancel()
        samplingTask = nil

        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
        if let monitor = globalKeyMonitor {
            NSEvent.removeMonitor(monitor)
            globalKeyMonitor = nil
        }
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
    }

    private func sampleCurrentCursor() {
        let hostTime = RecordingTimelineClock.currentHostTimeSeconds()
        let mapped = mapper.mapAppKitPoint(NSEvent.mouseLocation)
        writer.appendCursorSample(hostTime: hostTime, mappedPoint: mapped)
    }

    private func refreshWindowGeometryIfNeeded() {
        guard let windowID = trackedWindowID,
              let liveFrameCG = RecordingSourceResolver.liveWindowFrameCG(windowID: windowID),
              liveFrameCG != mapper.sourceFrameCG else {
            return
        }
        mapper.sourceFrameCG = liveFrameCG
        writer.appendGeometryUpdate(
            hostTime: RecordingTimelineClock.currentHostTimeSeconds(),
            sourceRectCG: liveFrameCG,
            displayBoundsCG: displayBoundsCG,
            scaleFactor: scaleFactor
        )
    }

    private func installMouseMonitors() {
        let mask: NSEvent.EventTypeMask = [
            .leftMouseDown,
            .leftMouseUp,
            .rightMouseDown,
            .rightMouseUp,
            .otherMouseDown,
            .otherMouseUp,
            .scrollWheel,
        ]

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleMouseEvent(event)
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleMouseEvent(event)
            return event
        }
    }

    private func installOptionalKeyTimingMonitors() {
        guard InputMonitoringPermission.isGranted else {
            keyTimingEnabled = false
            return
        }

        // Record ONLY event timing — never read characters, key codes, or modifier flags.
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKeyDownTimingOnly(event: event)
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKeyDownTimingOnly(event: event)
            return event
        }
        keyTimingEnabled = (globalKeyMonitor != nil || localKeyMonitor != nil)
    }

    private func handleMouseEvent(_ event: NSEvent) {
        guard isRunning else { return }
        let hostTime = Self.hostTime(for: event)
        let mapped = mapper.mapAppKitPoint(NSEvent.mouseLocation)

        switch event.type {
        case .leftMouseDown:
            writer.appendMouseDown(hostTime: hostTime, mappedPoint: mapped, button: .left, clickCount: event.clickCount)
        case .rightMouseDown:
            writer.appendMouseDown(hostTime: hostTime, mappedPoint: mapped, button: .right, clickCount: event.clickCount)
        case .otherMouseDown:
            writer.appendMouseDown(hostTime: hostTime, mappedPoint: mapped, button: .other, clickCount: event.clickCount)
        case .leftMouseUp:
            writer.appendMouseUp(hostTime: hostTime, mappedPoint: mapped, button: .left)
        case .rightMouseUp:
            writer.appendMouseUp(hostTime: hostTime, mappedPoint: mapped, button: .right)
        case .otherMouseUp:
            writer.appendMouseUp(hostTime: hostTime, mappedPoint: mapped, button: .other)
        case .scrollWheel:
            writer.appendScroll(
                hostTime: hostTime,
                mappedPoint: mapped,
                deltaX: Double(event.scrollingDeltaX),
                deltaY: Double(event.scrollingDeltaY),
                isPrecise: event.hasPreciseScrollingDeltas
            )
        default:
            break
        }
    }

    private func handleKeyDownTimingOnly(event: NSEvent) {
        guard isRunning else { return }
        writer.appendKeyDownTiming(hostTime: Self.hostTime(for: event))
    }

    /// Uses the HID event's own uptime timestamp when valid (same monotonic clock domain as
    /// `CMClockGetHostTimeClock()`), falling back to the current host clock for synthetic events.
    private static func hostTime(for event: NSEvent) -> Double {
        let now = RecordingTimelineClock.currentHostTimeSeconds()
        let timestamp = event.timestamp
        if timestamp.isFinite, timestamp > 0, abs(timestamp - now) < 10.0 {
            return timestamp
        }
        return now
    }
}
