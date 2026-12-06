import SwiftUI

/// Transport bar beneath the preview stage with Play/Pause, frame stepping, J/K/L speed badge,
/// monospaced timecodes, and quick zoom-segment actions.
struct RecordingTransportBarView: View {
    let model: RecordingEditorModel
    let onFocusWorkspace: () -> Void
    @Environment(\.undoManager) private var undoManager

    init(model: RecordingEditorModel, onFocusWorkspace: @escaping () -> Void = {}) {
        self.model = model
        self.onFocusWorkspace = onFocusWorkspace
    }

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) {
                Button("Step Backward", systemImage: "backward.frame.fill") {
                    model.step(bySeconds: -1.0)
                    onFocusWorkspace()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Back 1 second (⇧←) · ← steps one frame")

                Button(
                    model.isPlaying ? "Pause" : "Play",
                    systemImage: model.isPlaying ? "pause.fill" : "play.fill"
                ) {
                    model.togglePlayPause()
                    onFocusWorkspace()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .help("Play or Pause (Space · J/K/L shuttle)")

                Button("Step Forward", systemImage: "forward.frame.fill") {
                    model.step(bySeconds: 1.0)
                    onFocusWorkspace()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Forward 1 second (⇧→) · → steps one frame")
            }

            if abs(model.playbackRate) > 0.01 && abs(model.playbackRate - 1.0) > 0.01 {
                Text("\(Int(model.playbackRate.rounded()))×")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: .capsule)
                    .accessibilityLabel("Playback speed \(Int(model.playbackRate.rounded()))x")
            }

            HStack(spacing: 4) {
                Text(Self.formatTimecode(model.currentTime))
                    .foregroundStyle(.primary)
                Text("/")
                    .foregroundStyle(.tertiary)
                Text(Self.formatTimecode(model.totalDuration))
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .monospacedDigit()
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                "Playhead \(Self.formatTimecode(model.currentTime)) of \(Self.formatTimecode(model.totalDuration))"
            )

            Spacer(minLength: 8)

            if model.isTrimmed {
                Label(
                    "Clip \(Self.formatTimecode(model.trimmedDuration))",
                    systemImage: "scissors"
                )
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.quaternary, in: .capsule)
            }

            Button {
                model.addSegmentAtPlayhead(undoManager: undoManager)
                onFocusWorkspace()
            } label: {
                Label("Add Zoom", systemImage: "plus.magnifyingglass")
            }
            .controlSize(.small)
            .disabled(!model.canAddZoomSegment)
            .help(model.addZoomHelpText)

            if model.eventLog != nil {
                Button {
                    model.autoDetectSegments(undoManager: undoManager)
                    onFocusWorkspace()
                } label: {
                    Label("Auto-Detect", systemImage: "sparkles")
                }
                .controlSize(.small)
                .help("Re-detect auto zoom segments from recorded activity, keeping manual and edited ones")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: .rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(.separator, lineWidth: 0.5)
        }
    }

    static func formatTimecode(_ seconds: Double) -> String {
        let clamped = max(0.0, seconds.isFinite ? seconds : 0.0)
        let totalTenths = Int((clamped * 10.0).rounded())
        let tenths = totalTenths % 10
        let totalSeconds = totalTenths / 10
        let minutes = totalSeconds / 60
        let secs = totalSeconds % 60
        let minText = minutes.formatted(.number.precision(.integerLength(2...)))
        let secText = secs.formatted(.number.precision(.integerLength(2...)))
        return "\(minText):\(secText).\(tenths)"
    }
}
