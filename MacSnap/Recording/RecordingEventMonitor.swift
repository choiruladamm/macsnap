import AppKit
import CoreGraphics
import Foundation

/// Captures ~60 Hz cursor positions, mouse clicks, scroll events, optional key-down timing,
/// optional display-only keyboard shortcuts, and live window geometry updates into a `RecordingEventLogWriter`.
///
/// Privacy: key-down monitoring is strictly optional (only enabled if Input Monitoring
/// is already granted, never prompting automatically). When `recordShortcuts` is `false` (default),
/// ONLY timestamps are recorded — never characters, key codes, or modifier flags. When `recordShortcuts`
/// is `true`, only `⌘`/`⌃` combos, navigation/F-keys, and modified Delete keys are stored as display
/// glyphs (never plain typing, `⌥`-only character keys, or bare Delete), and nothing is recorded while
/// Secure Event Input is active.
///
/// Element-aware framing (#130): when Accessibility was already granted at recording start
/// (`accessibilityQueries` non-nil), each mouse-down also logs the frame and role of the element under the
/// pointer, and key-downs log the focused caret bounds at most every 0.5 s (never while Secure Event Input is on).
/// The reads run off the main thread.
final class RecordingEventMonitor {
    private static let cursorSampleInterval: Duration = .microseconds(16_667)
    private static let windowGeometryPollStride = 6

    private var mapper: RecordingCoordinateMapper
    private let writer: RecordingEventLogWriter
    private let trackedWindowID: CGWindowID?
    private let displayBoundsCG: CGRect
    private let scaleFactor: Double
    private nonisolated let recordShortcuts: Bool
    private let isSecureInputEnabled: () -> Bool
    private let keyCapResolver: (UInt16) -> String?
    private let accessibilitySampler: RecordingAccessibilitySampler?

    private(set) var keyTimingEnabled = false

    private var samplingTask: Task<Void, Never>?
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var keyTimingTap: CFMachPort?
    private var keyTimingTapSource: CFRunLoopSource?
    private var isRunning = false

    init(
        mapper: RecordingCoordinateMapper,
        writer: RecordingEventLogWriter,
        trackedWindowID: CGWindowID?,
        displayBoundsCG: CGRect,
        scaleFactor: Double,
        recordShortcuts: Bool = false,
        isSecureInputEnabled: @escaping () -> Bool = { RecordingShortcutFormatter.isSecureInputEnabled },
        keyCapResolver: @escaping (UInt16) -> String? = { RecordingShortcutFormatter.currentLayoutKeyCap(for: $0) },
        accessibilityQueries: RecordingAccessibilitySampler.Queries? = nil
    ) {
        self.mapper = mapper
        self.writer = writer
        self.trackedWindowID = trackedWindowID
        self.displayBoundsCG = displayBoundsCG
        self.scaleFactor = scaleFactor
        self.recordShortcuts = recordShortcuts
        self.isSecureInputEnabled = isSecureInputEnabled
        self.keyCapResolver = keyCapResolver
        self.accessibilitySampler = accessibilityQueries.map(RecordingAccessibilitySampler.init)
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
        if let accessibilitySampler {
            writer.accessibilityTiming = accessibilitySampler.timing
        }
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
        if let source = keyTimingTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            keyTimingTapSource = nil
        }
        if let tap = keyTimingTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            keyTimingTap = nil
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

    /// Installs a listen-only session event tap for key-down timing when Input Monitoring is
    /// granted right now (re-checked on every recording start, never prompts).
    /// The tap sees keys typed into any app, MacSnap included.
    private func installOptionalKeyTimingMonitors() {
        keyTimingEnabled = false
        guard InputMonitoringPermission.isGranted else { return }

        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: Self.keyTimingTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        keyTimingTap = tap
        keyTimingTapSource = source
        keyTimingEnabled = true
    }

    /// Runs on the main run loop. The tap is removed in `stop()` before the monitor goes away,
    /// so the unretained `userInfo` is valid whenever this fires.
    /// Privacy: when `recordShortcuts` is `false`, `event` is never inspected at all.
    private nonisolated static let keyTimingTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        if let userInfo {
            let monitor = Unmanaged<RecordingEventMonitor>.fromOpaque(userInfo).takeUnretainedValue()
            var keyCode: UInt16?
            var modifiers: RecordingShortcutModifiers = []
            var isAutoRepeat = false
            if type == .keyDown, monitor.recordShortcuts {
                keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
                modifiers = RecordingShortcutModifiers(cgEventFlags: event.flags)
                isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            }
            MainActor.assumeIsolated {
                monitor.handleKeyTimingTap(
                    type: type,
                    keyCode: keyCode,
                    modifiers: modifiers,
                    isAutoRepeat: isAutoRepeat
                )
            }
        }
        return Unmanaged.passUnretained(event)
    }

    private func handleKeyTimingTap(
        type: CGEventType,
        keyCode: UInt16?,
        modifiers: RecordingShortcutModifiers,
        isAutoRepeat: Bool
    ) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if isRunning, let tap = keyTimingTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
        case .keyDown:
            guard isRunning else { return }
            let hostTime = RecordingTimelineClock.currentHostTimeSeconds()
            writer.appendKeyDownTiming(hostTime: hostTime)
            let secureInput = isSecureInputEnabled()
            if !secureInput { requestCaretBounds(hostTime: hostTime) }
            guard recordShortcuts, !secureInput, let keyCode else { return }
            recordShortcutIfEligible(
                keyCode: keyCode,
                modifiers: modifiers,
                isAutoRepeat: isAutoRepeat,
                hostTime: hostTime
            )
        default:
            break
        }
    }

    /// Processes a synthetic key-down event through the exact same privacy filter used by the live tap.
    func handleKeyDownForTesting(
        keyCode: UInt16,
        modifiers: RecordingShortcutModifiers,
        isAutoRepeat: Bool = false,
        hostTime: Double
    ) {
        writer.appendKeyDownTiming(hostTime: hostTime)
        let secureInput = isSecureInputEnabled()
        if !secureInput { requestCaretBounds(hostTime: hostTime) }
        guard recordShortcuts, !secureInput else { return }
        recordShortcutIfEligible(
            keyCode: keyCode,
            modifiers: modifiers,
            isAutoRepeat: isAutoRepeat,
            hostTime: hostTime
        )
    }

    /// Processes a synthetic mouse-down (CG global point) through the same path as the live monitor.
    func handleMouseDownForTesting(atCG point: CGPoint, hostTime: Double) {
        writer.appendMouseDown(hostTime: hostTime, mappedPoint: mapper.mapCGPoint(point), button: .left, clickCount: 1)
        requestElementFrame(atCG: point, hostTime: hostTime)
    }

    /// #130: element under the click, logged with the click's own `hostTime` so the planner can match them.
    private func requestElementFrame(atCG point: CGPoint, hostTime: Double) {
        accessibilitySampler?.requestElement(atCG: point) { [weak self] frame, role in
            guard let self else { return }
            self.writer.appendElementFrame(hostTime: hostTime, frame: self.mapper.mapCGRect(frame), role: role)
        }
    }

    private func requestCaretBounds(hostTime: Double) {
        accessibilitySampler?.requestCaret(hostTime: hostTime) { [weak self] frame in
            guard let self else { return }
            self.writer.appendCaretBounds(hostTime: hostTime, frame: self.mapper.mapCGRect(frame))
        }
    }

    private func recordShortcutIfEligible(
        keyCode: UInt16,
        modifiers: RecordingShortcutModifiers,
        isAutoRepeat: Bool,
        hostTime: Double
    ) {
        if let display = RecordingShortcutFormatter.format(
            keyCode: keyCode,
            modifiers: modifiers,
            isSecureInputEnabled: false,
            isAutoRepeat: isAutoRepeat,
            keyCapResolver: keyCapResolver
        ) {
            writer.appendShortcut(hostTime: hostTime, display: display)
        }
    }

    private func handleMouseEvent(_ event: NSEvent) {
        guard isRunning else { return }
        let hostTime = Self.hostTime(for: event)
        let mouseLocation = NSEvent.mouseLocation
        let mapped = mapper.mapAppKitPoint(mouseLocation)
        if accessibilitySampler != nil, [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) {
            let point = RecordingCoordinateMapper.cgPoint(fromAppKitPoint: mouseLocation, primaryDisplayHeight: mapper.primaryDisplayHeight)
            requestElementFrame(atCG: point, hostTime: hostTime)
        }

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
