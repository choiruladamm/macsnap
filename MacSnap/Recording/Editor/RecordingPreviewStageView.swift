import CoreGraphics
import SwiftUI

/// Preview canvas hosting the live `AVPlayer` composition with click-to-focus selection
/// and a subtle focus reticle for the selected zoom segment.
struct RecordingPreviewStageView: View {
    let model: RecordingEditorModel
    let snapshotImage: CGImage?
    let onFocusWorkspace: () -> Void
    @Environment(\.undoManager) private var undoManager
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

    private var canSetFocus: Bool {
        model.project.autoZoomEnabled && (model.selectedSegment != nil || model.activeSegmentAtPlayhead != nil)
    }

    private var previewAspectRatio: CGFloat? {
        let size = model.previewOutputSize
        guard size.width > 0, size.height > 0 else { return nil }
        return size.width / size.height
    }

    var body: some View {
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
            focusOverlay
                .padding(10)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.separator, lineWidth: 1)
        }
        .overlay(alignment: .topLeading) {
            statusBadges
                .padding(18)
        }
        .overlay(alignment: .bottomTrailing) {
            if model.project.autoZoomEnabled && model.selectedSegment != nil {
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

    private var focusOverlay: some View {
        GeometryReader { proxy in
            let currentStageSize = proxy.size
            let activeContentRect = RecordingTimelineEditor.videoContentRect(
                in: currentStageSize,
                outputSize: model.previewOutputSize,
                sourceSize: model.sourceSize,
                frameStyle: model.project.frameStyle
            )

            ZStack(alignment: .topLeading) {
                Color.clear
                    .contentShape(.rect)
                    .onHover { hovering in
                        isHoveringVideo = hovering
                    }
                    .onTapGesture(coordinateSpace: .local) { location in
                        handleTap(at: location, contentRect: activeContentRect)
                    }
                    .accessibilityLabel("Video preview")
                    .accessibilityHint(
                        canSetFocus
                            ? "Click to set the focus point for the selected zoom segment."
                            : "Shows live recording preview."
                    )
                    .accessibilityAddTraits(canSetFocus ? .isButton : [])

                if model.project.autoZoomEnabled,
                   let segment = model.selectedSegment,
                   activeContentRect.width > 10,
                   activeContentRect.height > 10 {
                    let activeFocus = segment.contains(time: model.currentTime)
                        ? segment.focus(at: model.currentTime)
                        : segment.focus
                    let previewFocus = RecordingTimelineEditor.previewPoint(
                        for: activeFocus,
                        cameraRect: model.currentCameraRect
                    )
                    if previewFocus.x >= -0.05 && previewFocus.x <= 1.05
                        && previewFocus.y >= -0.05 && previewFocus.y <= 1.05 {
                        let pointX = Double(activeContentRect.minX) + previewFocus.x * Double(activeContentRect.width)
                        let pointY = Double(activeContentRect.minY) + previewFocus.y * Double(activeContentRect.height)

                        focusReticle(zoomLevel: segment.zoomLevel)
                            .position(x: pointX, y: pointY)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
    }

    private func focusReticle(zoomLevel: Double) -> some View {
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

            Text(zoomLevel, format: .number.precision(.fractionLength(1)))
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.black.opacity(0.72), in: .capsule)
        }
    }

    @ViewBuilder
    private var statusBadges: some View {
        HStack(spacing: 8) {
            if model.isPlayheadOutsideTrim {
                Label("Trimmed Out", systemImage: "scissors")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(.orange.opacity(0.88), in: .capsule)
            }

            if !model.project.autoZoomEnabled {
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

    private func handleTap(at location: CGPoint, contentRect: CGRect) {
        onFocusWorkspace()
        guard canSetFocus, contentRect.width > 1, contentRect.height > 1 else { return }
        let u = (Double(location.x) - Double(contentRect.minX)) / Double(contentRect.width)
        let v = (Double(location.y) - Double(contentRect.minY)) / Double(contentRect.height)
        guard u >= 0.0, u <= 1.0, v >= 0.0, v <= 1.0 else { return }
        model.handlePreviewClick(
            normalizedPoint: ZoomFocusPoint(x: u, y: v),
            undoManager: undoManager
        )
    }
}
