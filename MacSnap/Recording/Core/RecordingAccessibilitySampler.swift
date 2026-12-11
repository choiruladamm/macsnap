import CoreGraphics
import Foundation
import Synchronization

/// Runs the Accessibility reads behind element-aware framing (#130) on a background queue, so a slow or
/// hung app never stalls the main thread (capture, event monitor). At most one read is in flight: a click's
/// element read waits one deep behind it, other requests are dropped (`skippedCount`), and caret reads run at
/// most every `caretInterval`.
nonisolated final class RecordingAccessibilitySampler: Sendable {
    nonisolated struct Queries: Sendable {
        /// Element under a CG global point: frame (CG global points) and role. `nil` when nothing usable.
        var element: @Sendable (CGPoint) -> (frame: CGRect, role: RecordingEventLog.ElementRole)?
        /// Caret or selection bounds (CG global points) of the focused text element.
        var caret: @Sendable () -> CGRect?
    }

    static let caretInterval = 0.5

    private struct State {
        var inFlight = false
        var pendingElement: (@Sendable () -> Void)?
        var lastCaretRequest = -Double.infinity
        var timing = RecordingEventLog.AccessibilityTiming.zero
    }

    private let queries: Queries
    private let queue = DispatchQueue(label: "com.choiruladamm.macsnap.recording.accessibility", qos: .userInitiated)
    private let state = Mutex(State())

    init(queries: Queries) {
        self.queries = queries
    }

    var timing: RecordingEventLog.AccessibilityTiming {
        state.withLock { $0.timing }
    }

    /// Reads the element under `point` (CG global) off the main thread; `deliver` runs on the main actor.
    func requestElement(
        atCG point: CGPoint,
        deliver: @escaping @MainActor @Sendable (_ frame: CGRect, _ role: RecordingEventLog.ElementRole) -> Void
    ) {
        let element = queries.element
        submit(caretHostTime: nil, query: { element(point) }, deliver: { deliver($0.frame, $0.role) })
    }

    /// Reads the focused caret bounds unless one was read less than `caretInterval` before `hostTime`.
    func requestCaret(hostTime: Double, deliver: @escaping @MainActor @Sendable (_ frame: CGRect) -> Void) {
        submit(caretHostTime: hostTime, query: queries.caret, deliver: deliver)
    }

    private func submit<Result: Sendable>(
        caretHostTime: Double?,
        query: @escaping @Sendable () -> Result?,
        deliver: @escaping @MainActor @Sendable (Result) -> Void
    ) {
        let clock = ContinuousClock()
        let handOffStart = clock.now
        let job: @Sendable () -> Void = { [self] in run(query, deliver: deliver) }
        let accepted = state.withLock { state -> Bool in
            if let caretHostTime, caretHostTime - state.lastCaretRequest < Self.caretInterval { return false }
            guard !state.inFlight else {
                // A click's element waits one deep behind the read in flight (a newer click replaces it);
                // a caret read is simply dropped, the next key-down asks again.
                if caretHostTime == nil {
                    if state.pendingElement != nil { state.timing.skippedCount += 1 }
                    state.pendingElement = job
                } else {
                    state.timing.skippedCount += 1
                }
                return false
            }
            state.inFlight = true
            if let caretHostTime { state.lastCaretRequest = caretHostTime }
            return true
        }
        if accepted {
            queue.async(execute: job)
        }
        let handOff = Self.seconds(clock.now - handOffStart)
        state.withLock { $0.timing.mainThreadSeconds += handOff }
    }

    /// Runs on `queue`.
    private func run<Result: Sendable>(
        _ query: @Sendable () -> Result?,
        deliver: @escaping @MainActor @Sendable (Result) -> Void
    ) {
        let clock = ContinuousClock()
        let queryStart = clock.now
        let result = query()
        let seconds = Self.seconds(clock.now - queryStart)
        let next = state.withLock { state -> (@Sendable () -> Void)? in
            state.timing.queryCount += 1
            if result == nil { state.timing.failedCount += 1 }
            state.timing.totalQuerySeconds += seconds
            state.timing.maxQuerySeconds = max(state.timing.maxQuerySeconds, seconds)
            let next = state.pendingElement
            state.pendingElement = nil
            state.inFlight = next != nil
            return next
        }
        if let result {
            Task { @MainActor in deliver(result) }
        }
        if let next {
            queue.async(execute: next)
        }
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) * 1e-18
    }
}
