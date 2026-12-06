import SwiftUI

/// Transport bar beneath the preview stage with Play/Pause, frame stepping, J/K/L speed badge,
/// monospaced timecodes, and quick zoom-segment actions.
struct RecordingTransportBarView: View {
    let model: RecordingEditorModel
    let onFocusWorkspace: () -> Void
    @Environment(\.undoManager) private var undoManager
    @ScaledMetric(relativeTo: .body) private var stepSymbolSize = 15.0
    @ScaledMetric(relativeTo: .caption2) private var stepDigitSize = 7.5

    init(model: RecordingEditorModel, onFocusWorkspace: @escaping () -> Void = {}) {
        self.model = model
        self.onFocusWorkspace = onFocusWorkspace
    }

    private var displayedCurrentTimecode: String {
        if model.isPlaying {
            Self.formatTimecode(model.currentTime)
        } else {
            Self.formatFrameTimecode(model.currentTime, frameRate: model.frameRate)
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Button {
                    model.step(bySeconds: -1.0)
                    onFocusWorkspace()
                } label: {
                    secondStepIcon(isForward: false)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Back 1 second")
                .help("Back 1 s (⇧←) · ← steps one frame")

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

                Button {
                    model.step(bySeconds: 1.0)
                    onFocusWorkspace()
                } label: {
                    secondStepIcon(isForward: true)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Forward 1 second")
                .help("Forward 1 s (⇧→) · → steps one frame")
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
                // Reserve the wider paused width so "/ total" doesn't shift on play/pause.
                ZStack(alignment: .trailing) {
                    Text(verbatim: "00:00 f00").hidden()
                    Text(displayedCurrentTimecode)
                        .foregroundStyle(.primary)
                }
                Text("/")
                    .foregroundStyle(.tertiary)
                Text(Self.formatTimecode(model.totalDuration))
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .monospacedDigit()
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                "Playhead \(displayedCurrentTimecode) of \(Self.formatTimecode(model.totalDuration))"
            )

            Spacer(minLength: 4)

            if model.isTrimmed {
                Label(
                    "Clip \(Self.formatTimecode(model.trimmedDuration))",
                    systemImage: "scissors"
                )
                .font(.caption)
                .monospacedDigit()
                .lineLimit(1)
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
                    Label(RecordingEditorModel.autoDetectTitle, systemImage: RecordingEditorModel.autoDetectSymbolName)
                }
                .controlSize(.small)
                .help(RecordingEditorModel.autoDetectHelpText)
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

    private func secondStepIcon(isForward: Bool) -> some View {
        ZStack {
            Image(systemName: isForward ? "goforward" : "gobackward")
                .font(.system(size: stepSymbolSize, weight: .regular))
            Text("1")
                .font(.system(size: stepDigitSize, weight: .bold, design: .rounded))
                .offset(y: 1.2)
        }
        .frame(width: 22, height: 22)
        .contentShape(.rect)
        .accessibilityHidden(true)
    }

    /// Formats `seconds` as `mm:ss.t` using integer math (no Foundation formatting at 30 Hz).
    static func formatTimecode(_ seconds: Double) -> String {
        let clamped = max(0.0, seconds.isFinite ? seconds : 0.0)
        let totalTenths = Int((clamped * 10.0).rounded())
        let tenths = totalTenths % 10
        let totalSeconds = totalTenths / 10
        let minutes = totalSeconds / 60
        let secs = totalSeconds % 60
        return "\(twoDigits(minutes)):\(twoDigits(secs)).\(tenths)"
    }

    /// Formats `seconds` as `mm:ss fFF` (frame within the second) using integer math so single-frame steps
    /// visibly change the readout. Seconds come from real time and only the frame number from the rate, so
    /// non-integer rates (29.97, VFR fallbacks) never drift from the `mm:ss.t` readout.
    static func formatFrameTimecode(_ seconds: Double, frameRate: Double) -> String {
        let clamped = max(0.0, seconds.isFinite ? seconds : 0.0)
        let safeFrameRate = max(1.0, frameRate.isFinite ? frameRate : 60.0)
        let fps = max(1, Int(safeFrameRate.rounded()))
        var totalSeconds = Int(clamped)
        var frame = Int(((clamped - Double(totalSeconds)) * safeFrameRate).rounded())
        if frame >= fps {
            frame = 0
            totalSeconds += 1
        }
        let minutes = totalSeconds / 60
        let secs = totalSeconds % 60
        return "\(twoDigits(minutes)):\(twoDigits(secs)) f\(twoDigits(frame))"
    }

    private static func twoDigits(_ value: Int) -> String {
        value < 10 ? "0\(value)" : "\(value)"
    }
}
