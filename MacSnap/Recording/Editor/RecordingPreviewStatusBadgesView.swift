import SwiftUI

/// Isolated top-leading preview status pills ("Trimmed Out", "Zoom Off") so trim boundary crossings
/// do not invalidate the enclosing `RecordingPreviewStageView` body.
struct RecordingPreviewStatusBadgesView: View {
    let model: RecordingEditorModel

    var body: some View {
        #if MACSNAP_RENDER_METRICS
        let _ = RecordingEditorRenderMetrics.previewStatusBadgesBody += 1
        #endif
        HStack(spacing: 8) {
            if model.isPlayheadOutsideTrim {
                Label("Trimmed Out", systemImage: "scissors")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(.orange.opacity(0.88), in: .capsule)
            }

            if !model.autoZoomEnabled {
                Label("Zoom Off", systemImage: "minus.magnifyingglass")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(.regularMaterial, in: .capsule)
                    .overlay {
                        Capsule().strokeBorder(.separator, lineWidth: 0.5)
                    }
            }
        }
    }
}
