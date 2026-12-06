import Foundation

/// Pure deterministic timeline that turns recorded display-only shortcut events into
/// smoothly faded, repeat-stacked overlay pills (`"⌘Z ×3"`).
nonisolated struct ShortcutOverlayTimeline: Equatable, Sendable {
    static let defaultDisplayDuration = 1.2
    static let defaultFadeInDuration = 0.14
    static let defaultFadeOutDuration = 0.28
    static let defaultStackWindow = 1.0

    nonisolated struct Cue: Equatable, Sendable {
        let display: String
        let pressTimes: [Double]
        let startTime: Double
        let endTime: Double
        let wasTruncated: Bool
    }

    let cues: [Cue]
    let displayDuration: Double
    let fadeInDuration: Double
    let fadeOutDuration: Double
    let stackWindow: Double

    var isEmpty: Bool {
        cues.isEmpty
    }

    init(
        events: [RecordingEventLog.ShortcutEvent],
        displayDuration: Double = ShortcutOverlayTimeline.defaultDisplayDuration,
        fadeInDuration: Double = ShortcutOverlayTimeline.defaultFadeInDuration,
        fadeOutDuration: Double = ShortcutOverlayTimeline.defaultFadeOutDuration,
        stackWindow: Double = ShortcutOverlayTimeline.defaultStackWindow
    ) {
        let safeDisplay = max(0.05, displayDuration.isFinite ? displayDuration : Self.defaultDisplayDuration)
        let safeFadeIn = min(max(0.0, fadeInDuration.isFinite ? fadeInDuration : Self.defaultFadeInDuration), safeDisplay * 0.5)
        let safeFadeOut = min(max(0.0, fadeOutDuration.isFinite ? fadeOutDuration : Self.defaultFadeOutDuration), safeDisplay * 0.5)
        let safeStack = max(0.0, stackWindow.isFinite ? stackWindow : Self.defaultStackWindow)

        self.displayDuration = safeDisplay
        self.fadeInDuration = safeFadeIn
        self.fadeOutDuration = safeFadeOut
        self.stackWindow = safeStack

        let sorted = events
            .filter { $0.t.isFinite && !$0.display.isEmpty }
            .sorted { $0.t < $1.t }

        var built: [Cue] = []
        built.reserveCapacity(sorted.count)

        for event in sorted {
            if let last = built.last,
               last.display == event.display,
               let lastPress = last.pressTimes.last,
               event.t - lastPress <= safeStack {
                var times = last.pressTimes
                times.append(event.t)
                built[built.count - 1] = Cue(
                    display: last.display,
                    pressTimes: times,
                    startTime: last.startTime,
                    endTime: event.t + safeDisplay,
                    wasTruncated: false
                )
            } else {
                if let last = built.last, event.t < last.endTime {
                    built[built.count - 1] = Cue(
                        display: last.display,
                        pressTimes: last.pressTimes,
                        startTime: last.startTime,
                        endTime: max(last.startTime, event.t),
                        wasTruncated: true
                    )
                }
                built.append(
                    Cue(
                        display: event.display,
                        pressTimes: [event.t],
                        startTime: event.t,
                        endTime: event.t + safeDisplay,
                        wasTruncated: false
                    )
                )
            }
        }

        self.cues = built
    }

    /// Evaluates the active shortcut overlay pill at `time` (seconds on video timeline), or `nil` when hidden.
    func state(at time: Double) -> ShortcutOverlayState? {
        guard time.isFinite, !cues.isEmpty else { return nil }

        // Binary search for the last cue whose `startTime <= time`.
        var low = 0
        var high = cues.count - 1
        var matchIndex: Int?
        while low <= high {
            let mid = (low + high) / 2
            if cues[mid].startTime <= time {
                matchIndex = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }

        guard let index = matchIndex else { return nil }
        let cue = cues[index]
        guard time >= cue.startTime, time < cue.endTime else { return nil }

        let repeatCount = max(1, cue.pressTimes.count(where: { $0 <= time + 1e-9 }))

        let elapsed = time - cue.startTime
        let fadeIn: Double = if fadeInDuration > 0, elapsed < fadeInDuration {
            1.0 - pow(1.0 - (elapsed / fadeInDuration), 2.0)
        } else {
            1.0
        }

        let remaining = cue.endTime - time
        let fadeOut: Double = if !cue.wasTruncated, fadeOutDuration > 0, remaining < fadeOutDuration {
            smoothstep(remaining / fadeOutDuration)
        } else {
            1.0
        }

        let opacity = min(max(fadeIn * fadeOut, 0.0), 1.0)
        guard opacity > 0.001 else { return nil }

        return ShortcutOverlayState(
            display: cue.display,
            repeatCount: repeatCount,
            opacity: opacity
        )
    }

    private func smoothstep(_ t: Double) -> Double {
        let clamped = min(max(t, 0.0), 1.0)
        return clamped * clamped * (3.0 - 2.0 * clamped)
    }
}
