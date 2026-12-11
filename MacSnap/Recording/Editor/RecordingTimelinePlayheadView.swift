import SwiftUI

/// Isolated playhead knob and hairline so 30 Hz `currentTime` updates re-evaluate only this overlay,
/// leaving the ruler, filmstrip, waveform canvas, and zoom track untouched. Also reports each playhead
/// move so a zoomed timeline can page to keep it in view without subscribing to `currentTime` itself.
struct RecordingTimelinePlayheadView: View {
    let model: RecordingEditorModel
    let tracksWidth: Double
    let totalHeight: Double
    var onTimeChange: (Double) -> Void = { _ in }

    private var playheadX: Double {
        RecordingTimelineZoomGeometry.x(
            forTime: model.currentTime,
            totalDuration: max(0.001, model.totalDuration),
            contentWidth: tracksWidth
        )
    }

    var body: some View {
        #if MACSNAP_RENDER_METRICS
        let _ = RecordingEditorRenderMetrics.timelinePlayheadBody += 1
        #endif
        VStack(spacing: 0) {
            Capsule()
                .fill(.red)
                .frame(width: 10, height: 10)
            Rectangle()
                .fill(.red)
                .frame(width: 2, height: max(20, totalHeight - 10))
        }
        .offset(x: playheadX - 5)
        .allowsHitTesting(false)
        .onChange(of: model.currentTime) { _, time in
            onTimeChange(time)
        }
    }
}
