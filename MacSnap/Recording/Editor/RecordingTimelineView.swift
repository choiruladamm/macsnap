import AppKit
import SwiftUI

/// Multi-track timeline displaying a time ruler, thumbnail strip with trim handles,
/// audio waveform track, interactive zoom segment track, and draggable playhead.
struct RecordingTimelineView: View {
    let model: RecordingEditorModel
    let onFocusWorkspace: () -> Void

    init(model: RecordingEditorModel, onFocusWorkspace: @escaping () -> Void = {}) {
        self.model = model
        self.onFocusWorkspace = onFocusWorkspace
    }

    @State private var tracksWidth = 0.0
    @State private var snapGuideTime: Double?

    private static let labelColumnWidth = 64.0
    private static let rulerHeight = 22.0
    private static let videoTrackHeight = 48.0
    private static let audioTrackHeight = 28.0
    private static let zoomTrackHeight = 34.0
    private static let totalTracksHeight = rulerHeight + videoTrackHeight + audioTrackHeight + zoomTrackHeight + 18.0
    /// Pointer distance within which drags snap to the playhead, trim, and segment edges.
    static let snapThresholdPoints = 8.0

    var body: some View {
        #if MACSNAP_RENDER_METRICS
        let _ = RecordingEditorRenderMetrics.timelineBody += 1
        #endif
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                // Track headers column
                VStack(spacing: 6) {
                    Color.clear
                        .frame(height: Self.rulerHeight)

                    trackHeader(title: "Video", systemImage: "film", height: Self.videoTrackHeight)
                    trackHeader(title: "Audio", systemImage: "waveform", height: Self.audioTrackHeight)
                    trackHeader(title: "Zoom", systemImage: "magnifyingglass", height: Self.zoomTrackHeight)
                }
                .frame(width: Self.labelColumnWidth)
                .padding(.trailing, 8)

                // Interactive timeline tracks area
                VStack(spacing: 6) {
                    RecordingTimelineRulerView(
                        model: model,
                        tracksWidth: tracksWidth,
                        height: Self.rulerHeight,
                        onFocusWorkspace: onFocusWorkspace
                    )
                    RecordingTimelineVideoStripView(
                        model: model,
                        tracksWidth: tracksWidth,
                        height: Self.videoTrackHeight,
                        onFocusWorkspace: onFocusWorkspace,
                        onUpdateSnapGuide: updateSnapGuide
                    )
                    RecordingTimelineAudioWaveformView(
                        model: model,
                        tracksWidth: tracksWidth,
                        height: Self.audioTrackHeight,
                        onFocusWorkspace: onFocusWorkspace
                    )
                    RecordingTimelineZoomTrackView(
                        model: model,
                        tracksWidth: tracksWidth,
                        height: Self.zoomTrackHeight,
                        onFocusWorkspace: onFocusWorkspace,
                        onUpdateSnapGuide: updateSnapGuide
                    )
                }
                .frame(minWidth: 0, maxWidth: .infinity)
                .onGeometryChange(for: Double.self) { proxy in
                    max(0.0, Double(proxy.size.width))
                } action: { width in
                    tracksWidth = width
                }
                .overlay(alignment: .topLeading) {
                    if tracksWidth > 1 {
                        snapGuideOverlay
                        RecordingTimelinePlayheadView(
                            model: model,
                            tracksWidth: tracksWidth,
                            totalHeight: Self.totalTracksHeight
                        )
                    }
                }
            }
        }
        .padding(12)
        .background(.regularMaterial, in: .rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.separator, lineWidth: 1)
        }
    }

    private func trackHeader(title: String, systemImage: String, height: Double) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .frame(height: height)
    }

    /// Shows the snap guide and plays a light alignment haptic each time a new target engages.
    private func updateSnapGuide(_ target: Double?) {
        if let target, target != snapGuideTime {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        if snapGuideTime != target {
            snapGuideTime = target
        }
    }

    @ViewBuilder
    private var snapGuideOverlay: some View {
        if let snapGuideTime {
            let totalDuration = max(0.001, model.totalDuration)
            Rectangle()
                .fill(Color.orange)
                .frame(width: 1, height: Self.totalTracksHeight)
                .offset(x: (snapGuideTime / totalDuration) * tracksWidth)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
