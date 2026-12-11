import CoreGraphics
import SwiftUI

/// Transparent click-to-focus layer over the video stage; isolates playhead-active accessibility
/// state and focus reticle positioning from `RecordingPreviewStageView`.
struct RecordingPreviewFocusOverlayView: View {
    let model: RecordingEditorModel
    @Binding var isHoveringVideo: Bool
    let onFocusWorkspace: () -> Void
    @Environment(\.undoManager) private var undoManager

    private var canSetFocus: Bool { Self.canSetFocus(model) }

    private static func canSetFocus(_ model: RecordingEditorModel) -> Bool {
        model.autoZoomEnabled && (model.selectedSegmentID != nil || model.hasActiveSegmentAtPlayhead)
    }

    var body: some View {
        GeometryReader { proxy in
            let currentStageSize = proxy.size
            let activeContentRect = RecordingTimelineEditor.videoContentRect(
                in: currentStageSize,
                outputSize: model.previewOutputSize,
                sourceSize: model.sourceSize,
                frameStyle: model.frameStyle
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

                if model.autoZoomEnabled,
                   model.selectedSegmentID != nil,
                   activeContentRect.width > 10,
                   activeContentRect.height > 10 {
                    RecordingPreviewFocusReticleView(
                        model: model,
                        contentRect: activeContentRect
                    )
                }
            }
        }
    }

    private func handleTap(at location: CGPoint, contentRect: CGRect) {
        onFocusWorkspace()
        Self.applyTap(at: location, contentRect: contentRect, model: model, undoManager: undoManager)
    }

    /// Inside the video: set focus / select the active segment (when allowed). Outside it
    /// (letterbox or frame padding): clear any selection so the inspector returns to recording settings.
    static func applyTap(at location: CGPoint, contentRect: CGRect, model: RecordingEditorModel, undoManager: UndoManager?) {
        guard contentRect.width > 1, contentRect.height > 1 else { return }
        let u = (Double(location.x) - Double(contentRect.minX)) / Double(contentRect.width)
        let v = (Double(location.y) - Double(contentRect.minY)) / Double(contentRect.height)
        guard (0.0...1.0).contains(u), (0.0...1.0).contains(v) else {
            if model.selectedSegmentID != nil || model.isTrimSelected {
                model.clearSelection()
            }
            return
        }
        guard canSetFocus(model) else { return }
        model.handlePreviewClick(
            normalizedPoint: ZoomFocusPoint(x: u, y: v),
            undoManager: undoManager
        )
    }
}
