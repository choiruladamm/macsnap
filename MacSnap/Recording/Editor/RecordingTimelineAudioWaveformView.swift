import SwiftUI

/// Audio waveform timeline track. Shows explicit empty, loading, and unavailable states, and
/// subscribes only to waveform/trim properties so playback and zoom-segment drags skip re-drawing.
struct RecordingTimelineAudioWaveformView: View {
    let model: RecordingEditorModel
    let tracksWidth: Double
    let height: Double
    let onFocusWorkspace: () -> Void

    private var totalDuration: Double {
        max(0.001, model.totalDuration)
    }

    var body: some View {
        #if MACSNAP_RENDER_METRICS
        let _ = RecordingEditorRenderMetrics.timelineAudioWaveformBody += 1
        #endif
        let status = model.waveformStatus
        let trimRange = model.trimRange

        ZStack {
            RoundedRectangle(cornerRadius: 6)
                .fill(.quaternary.opacity(0.55))

            switch status {
            case .noAudio:
                Label("No audio", systemImage: "speaker.slash")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .loading:
                Text("Loading audio…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .unavailable:
                Label("Waveform unavailable", systemImage: "waveform.slash")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .loaded:
                Canvas { context, size in
                    let samples = model.waveformSamples
                    guard !samples.isEmpty else { return }
                    let width = Double(size.width)
                    let height = Double(size.height)
                    let midY = height * 0.5
                    let step = width / Double(samples.count)
                    let barWidth = max(1.0, step * 0.68)

                    for (index, amplitude) in samples.enumerated() {
                        let x = Double(index) * step
                        let timeFraction = (Double(index) + 0.5) / Double(samples.count)
                        let seconds = timeFraction * totalDuration
                        let insideTrim = trimRange.contains(seconds)
                        let barHeight = max(2.0, Double(amplitude) * (height - 6.0))
                        let rect = CGRect(
                            x: x,
                            y: midY - barHeight * 0.5,
                            width: barWidth,
                            height: barHeight
                        )
                        let color: Color = insideTrim ? .accentColor.opacity(0.65) : .secondary.opacity(0.28)
                        context.fill(Path(roundedRect: rect, cornerRadius: barWidth * 0.5), with: .color(color))
                    }
                }
                .padding(.horizontal, 2)
                .accessibilityHidden(true)
            }
        }
        .frame(height: height)
        .contentShape(.rect)
        .gesture(scrubGesture)
        .accessibilityElement(children: .combine)
        .accessibilityHidden(status == .loaded)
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
}
