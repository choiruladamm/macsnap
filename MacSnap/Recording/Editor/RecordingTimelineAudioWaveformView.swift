import SwiftUI

/// Audio waveform timeline track. Shows explicit empty, loading, and unavailable states, and
/// subscribes only to waveform/trim properties so playback and zoom-segment drags skip re-drawing.
struct RecordingTimelineAudioWaveformView: View {
    let model: RecordingEditorModel
    let tracksWidth: Double
    let visibleWindow: RecordingTimelineVisibleWindow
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
                waveformTiles(trimRange: trimRange)
            }
        }
        .frame(height: height)
        .contentShape(.rect)
        .gesture(scrubGesture)
        .accessibilityElement(children: .combine)
        .accessibilityHidden(status == .loaded)
    }

    /// Lazily drawn waveform tiles. Bars keep a fixed on-screen pitch and resample (interpolate) the cached
    /// amplitude envelope at each bar's time, so zooming never regenerates audio data.
    private func waveformTiles(trimRange: RecordingTrimRange) -> some View {
        let samples = model.waveformSamples
        let contentWidth = tracksWidth
        let duration = totalDuration
        return RecordingTimelineTiledTrack(
            window: visibleWindow,
            contentWidth: contentWidth,
            maxTileWidth: 512,
            height: height
        ) { _, tileMinX, _, _ in
                Canvas { context, size in
                    Self.drawBars(
                        in: &context,
                        size: size,
                        tileMinX: tileMinX,
                        contentWidth: contentWidth,
                        totalDuration: duration,
                        samples: samples,
                        trimRange: trimRange
                    )
                }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }

    private static let barPitch = 4.0

    private static func drawBars(
        in context: inout GraphicsContext,
        size: CGSize,
        tileMinX: Double,
        contentWidth: Double,
        totalDuration: Double,
        samples: [Float],
        trimRange: RecordingTrimRange
    ) {
        guard !samples.isEmpty, contentWidth > 1 else { return }
        let height = Double(size.height)
        let midY = height * 0.5
        let barWidth = barPitch * 0.68
        let tileMaxX = tileMinX + Double(size.width)
        var barIndex = Int((tileMinX / barPitch).rounded(.down))
        while true {
            let x = Double(barIndex) * barPitch
            guard x < tileMaxX, x < contentWidth else { break }
            barIndex += 1
            let fraction = min(1.0, (x + barPitch * 0.5) / contentWidth)
            let amplitude = resampledAmplitude(samples, at: fraction)
            let seconds = fraction * totalDuration
            let barHeight = max(2.0, amplitude * (height - 6.0))
            let rect = CGRect(x: x - tileMinX, y: midY - barHeight * 0.5, width: barWidth, height: barHeight)
            let color: Color = trimRange.contains(seconds) ? .accentColor.opacity(0.65) : .secondary.opacity(0.28)
            context.fill(Path(roundedRect: rect, cornerRadius: barWidth * 0.5), with: .color(color))
        }
    }

    /// Linear interpolation of the amplitude envelope at `fraction` (0...1) of the clip.
    static func resampledAmplitude(_ samples: [Float], at fraction: Double) -> Double {
        guard !samples.isEmpty else { return 0 }
        let position = min(max(fraction * Double(samples.count) - 0.5, 0.0), Double(samples.count - 1))
        let lower = Int(position.rounded(.down))
        let upper = min(samples.count - 1, lower + 1)
        let t = position - Double(lower)
        return Double(samples[lower]) * (1 - t) + Double(samples[upper]) * t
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
        model.seek(
            to: RecordingTimelineZoomGeometry.time(forX: x, totalDuration: totalDuration, contentWidth: tracksWidth),
            exact: exact
        )
    }
}
