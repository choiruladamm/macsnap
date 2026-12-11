import SwiftUI

/// Compact −/+/Fit timeline zoom control in the timeline header, carrying ⌘− / ⌘+ (⌘=) / ⌘0.
struct RecordingTimelineZoomControlsView: View {
    let model: RecordingEditorModel
    let onFocusWorkspace: () -> Void

    var body: some View {
        let zoomValue = "\(Int((model.timelineZoom * 100).rounded())) percent"
        HStack(spacing: 0) {
            Button("Zoom Out Timeline", systemImage: "minus.magnifyingglass") {
                model.zoomTimelineOut()
                onFocusWorkspace()
            }
            .keyboardShortcut("-", modifiers: .command)
            .disabled(!model.canZoomTimelineOut)
            .help("Zoom out timeline (⌘−)")
            .accessibilityValue(zoomValue)

            Button("Zoom In Timeline", systemImage: "plus.magnifyingglass") {
                model.zoomTimelineIn()
                onFocusWorkspace()
            }
            .keyboardShortcut("=", modifiers: .command)
            .disabled(!model.canZoomTimelineIn)
            .help("Zoom in timeline (⌘+) · pinch to zoom")
            .accessibilityValue(zoomValue)
            .background {
                // ⌘+ alias (⇧⌘= on most layouts) for the same action.
                Button("Zoom In Timeline") {
                    model.zoomTimelineIn()
                }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(!model.canZoomTimelineIn)
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }

            Button {
                model.fitTimeline()
                onFocusWorkspace()
            } label: {
                Text("Fit")
                    .font(.caption2.weight(.semibold))
            }
            .keyboardShortcut("0", modifiers: .command)
            .disabled(!model.canZoomTimelineOut)
            .help("Fit whole clip (⌘0)")
            .accessibilityLabel("Fit Timeline")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}
