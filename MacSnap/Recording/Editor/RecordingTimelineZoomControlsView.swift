import SwiftUI

/// Compact −/+/Fit timeline zoom control in the timeline header, carrying ⌘− / ⌘+ (⌘=) / ⌘0.
struct RecordingTimelineZoomControlsView: View {
    let model: RecordingEditorModel
    let onFocusWorkspace: () -> Void

    var body: some View {
        let zoomValue = "\(Int((model.timelineZoom * 100).rounded())) percent"
        HStack(spacing: 0) {
            Text(Self.zoomLabel(model.timelineZoom))
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .padding(.trailing, 2)
                .accessibilityHidden(true)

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
                    onFocusWorkspace()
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

    /// Compact zoom readout: "1×", "2.5×", "64×" (one decimal below 10×, integer math only).
    static func zoomLabel(_ zoom: Double) -> String {
        let safe = zoom.isFinite ? max(1.0, zoom) : 1.0
        if safe >= 9.95 {
            return "\(Int(safe.rounded()))×"
        }
        let tenths = Int((safe * 10).rounded())
        return tenths % 10 == 0 ? "\(tenths / 10)×" : "\(tenths / 10).\(tenths % 10)×"
    }
}
