import CoreGraphics
import SwiftUI

/// Preview canvas hosting the live `AVPlayer` composition with click-to-focus selection
/// and a subtle focus reticle for the selected zoom segment.
struct RecordingPreviewStageView: View {
    let model: RecordingEditorModel
    let snapshotImage: CGImage?
    let onFocusWorkspace: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isHoveringVideo = false

    init(
        model: RecordingEditorModel,
        snapshotImage: CGImage?,
        onFocusWorkspace: @escaping () -> Void = {}
    ) {
        self.model = model
        self.snapshotImage = snapshotImage
        self.onFocusWorkspace = onFocusWorkspace
    }

    private var previewAspectRatio: CGFloat? {
        let size = model.previewOutputSize
        guard size.width > 0, size.height > 0 else { return nil }
        return size.width / size.height
    }

    var body: some View {
        #if MACSNAP_RENDER_METRICS
        let _ = RecordingEditorRenderMetrics.previewStageBody += 1
        #endif
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(nsColor: .underPageBackgroundColor))

            Group {
                if let snapshotImage {
                    Image(decorative: snapshotImage, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    RecordingPlayerRepresentable(player: model.player)
                        .aspectRatio(previewAspectRatio, contentMode: .fit)
                }
            }
            .clipShape(.rect(cornerRadius: 10))
            .padding(10)

            // Transparent click-to-focus layer aligned over the rendered video stage.
            RecordingPreviewFocusOverlayView(
                model: model,
                isHoveringVideo: $isHoveringVideo,
                onFocusWorkspace: onFocusWorkspace
            )
            .padding(10)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.separator, lineWidth: 1)
        }
        .overlay(alignment: .topLeading) {
            RecordingPreviewStatusBadgesView(model: model)
                .padding(18)
        }
        .overlay(alignment: .bottomTrailing) {
            if model.autoZoomEnabled && model.selectedSegmentID != nil {
                Label("Click preview to set zoom focus", systemImage: "scope")
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: .capsule)
                    .overlay {
                        Capsule().strokeBorder(.separator, lineWidth: 0.5)
                    }
                    .padding(18)
                    .opacity(isHoveringVideo ? 1.0 : 0.0)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: isHoveringVideo)
                    .allowsHitTesting(false)
                    .accessibilityHidden(!isHoveringVideo)
            }
        }
    }
}
