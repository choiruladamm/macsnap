import CoreGraphics
import SwiftUI

/// Isolated focus reticle overlay shown only while a zoom segment is selected and auto-zoom is enabled,
/// so playhead-driven camera panning does not re-evaluate `RecordingPreviewStageView`.
struct RecordingPreviewFocusReticleView: View {
    let model: RecordingEditorModel
    let contentRect: CGRect

    var body: some View {
        #if MACSNAP_RENDER_METRICS
        let _ = RecordingEditorRenderMetrics.previewFocusReticleBody += 1
        #endif
        if let segment = model.selectedSegment {
            let activeFocus = segment.contains(time: model.currentTime)
                ? segment.focus(at: model.currentTime)
                : segment.focus
            let previewFocus = RecordingTimelineEditor.previewPoint(
                for: activeFocus,
                cameraRect: model.currentCameraRect
            )
            if previewFocus.x >= -0.05 && previewFocus.x <= 1.05
                && previewFocus.y >= -0.05 && previewFocus.y <= 1.05 {
                let pointX = Double(contentRect.minX) + previewFocus.x * Double(contentRect.width)
                let pointY = Double(contentRect.minY) + previewFocus.y * Double(contentRect.height)

                VStack(spacing: 4) {
                    ZStack {
                        Circle()
                            .strokeBorder(.white, lineWidth: 2)
                            .background(Circle().fill(Color.accentColor.opacity(0.22)))
                            .frame(width: 28, height: 28)
                            .shadow(color: .black.opacity(0.45), radius: 3)

                        Circle()
                            .fill(.white)
                            .frame(width: 5, height: 5)
                    }

                    Text(segment.zoomLevel, format: .number.precision(.fractionLength(1)))
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.72), in: .capsule)
                }
                .position(x: pointX, y: pointY)
                .allowsHitTesting(false)
            }
        }
    }
}
