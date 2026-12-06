import SwiftUI

/// Isolated timecode readout so 30 Hz `currentTime` ticks do not invalidate the rest of `RecordingTransportBarView`.
struct RecordingTransportTimecodeView: View {
    let model: RecordingEditorModel

    private var displayedCurrentTimecode: String {
        if model.isPlaying {
            RecordingTransportBarView.formatTimecode(model.currentTime)
        } else {
            RecordingTransportBarView.formatFrameTimecode(model.currentTime, frameRate: model.frameRate)
        }
    }

    var body: some View {
        #if MACSNAP_RENDER_METRICS
        let _ = RecordingEditorRenderMetrics.transportTimecodeBody += 1
        #endif
        let current = displayedCurrentTimecode
        let total = RecordingTransportBarView.formatTimecode(model.totalDuration)

        HStack(spacing: 4) {
            // Reserve the wider paused width so "/ total" doesn't shift on play/pause.
            ZStack(alignment: .trailing) {
                Text(verbatim: "00:00 f00").hidden()
                Text(current)
                    .foregroundStyle(.primary)
            }
            Text("/")
                .foregroundStyle(.tertiary)
            Text(total)
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .monospacedDigit()
        .lineLimit(1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Playhead \(current) of \(total)")
    }
}
