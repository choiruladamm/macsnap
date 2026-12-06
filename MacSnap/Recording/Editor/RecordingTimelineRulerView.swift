import SwiftUI

/// Timeline time ruler with adaptive tick marks and scrub gesture. Does not read `model.currentTime`
/// or `model.project` in `body`, avoiding invalidation during playback and segment drags.
struct RecordingTimelineRulerView: View {
    let model: RecordingEditorModel
    let tracksWidth: Double
    let height: Double
    let onFocusWorkspace: () -> Void

    private var totalDuration: Double {
        max(0.001, model.totalDuration)
    }

    var body: some View {
        #if MACSNAP_RENDER_METRICS
        let _ = RecordingEditorRenderMetrics.timelineRulerBody += 1
        #endif
        let tickInterval = Self.tickInterval(for: totalDuration, width: max(1.0, tracksWidth))
        let tickCount = max(1, Int(floor(totalDuration / tickInterval)))

        Canvas { context, size in
            guard size.width > 1 else { return }
            var seconds = 0.0
            while seconds <= totalDuration + 0.001 {
                let x = (seconds / totalDuration) * Double(size.width)
                let rect = CGRect(x: x, y: Double(size.height) - 7, width: 1, height: 7)
                context.fill(Path(rect), with: .color(.secondary.opacity(0.45)))
                seconds += tickInterval
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: height, maxHeight: height)
        .overlay(alignment: .bottomLeading) {
            if tracksWidth > 1 {
                ZStack(alignment: .bottomLeading) {
                    ForEach(0...tickCount, id: \.self) { index in
                        let seconds = Double(index) * tickInterval
                        if seconds <= totalDuration + 0.01 {
                            let x = (seconds / totalDuration) * tracksWidth
                            if x < tracksWidth - 36 {
                                Text(RecordingTransportBarView.formatTimecode(seconds))
                                    .font(.caption2)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .offset(x: x + 3, y: -8)
                            }
                        }
                    }
                }
                .allowsHitTesting(false)
            }
        }
        .clipped()
        .contentShape(.rect)
        .gesture(scrubGesture)
        .modifier(RecordingTimelineScrubberAccessibilityModifier(model: model))
    }

    private var scrubGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                onFocusWorkspace()
                model.pause()
                seekToX(Double(value.location.x))
            }
            .onEnded { value in
                seekToX(Double(value.location.x), exact: true)
            }
    }

    private func seekToX(_ x: Double, exact: Bool = false) {
        guard tracksWidth > 1 else { return }
        let fraction = min(max(x / tracksWidth, 0.0), 1.0)
        model.seek(to: fraction * totalDuration, exact: exact)
    }

    private static func tickInterval(for duration: Double, width: Double) -> Double {
        let desiredTickCount = max(2.0, width / 95.0)
        let rawStep = duration / desiredTickCount
        let niceSteps: [Double] = [0.5, 1, 2, 5, 10, 15, 30, 60, 120]
        return niceSteps.first { $0 >= rawStep } ?? 120.0
    }
}
