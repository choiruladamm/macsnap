import AVFoundation
import SwiftUI

/// Card preview: fixed 16:9 stage with first frame at rest, muted scrubbing as the pointer moves
/// across it, a duration badge, and drag-out of the recording file (to Finder, Mail, Slack…).
struct RecordingPostStopPreview: View {
    static let previewHeight = 196.0

    let model: RecordingPostStopModel
    /// Close button shows while the pointer is over the card (always with VoiceOver).
    let showsCloseButton: Bool
    var tracksPointer = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var player: AVPlayer?
    @State private var scrubFraction: Double?

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.quaternary)

            if let thumbnail = model.thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: "video")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }

            if let player, scrubFraction != nil {
                RecordingPlayerRepresentable(player: player)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.previewHeight)
        .overlay(alignment: .bottomTrailing) {
            Text(model.formattedDuration)
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.black.opacity(contrast == .increased ? 0.85 : 0.6), in: .capsule)
                .padding(6)
                .accessibilityHidden(true)
        }
        .overlay(alignment: .bottom) {
            if let scrubFraction {
                GeometryReader { proxy in
                    Rectangle()
                        .fill(.tint)
                        .frame(width: proxy.size.width * scrubFraction, height: 2)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
                .allowsHitTesting(false)
            }
        }
        .overlay {
            if tracksPointer {
                GeometryReader { proxy in
                    RecordingPostStopHoverTracker { location in
                        scrub(to: location, width: proxy.size.width)
                    }
                }
            }
        }
        .overlay(alignment: .topLeading) {
            Button("Close", systemImage: "xmark", action: model.dismiss)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .font(.caption2.weight(.bold))
                .foregroundStyle(contrast == .increased ? .primary : .secondary)
                .frame(width: 22, height: 22)
                .background(.regularMaterial, in: .circle)
                .overlay {
                    Circle()
                        .strokeBorder(
                            contrast == .increased ? AnyShapeStyle(.primary.opacity(0.4)) : AnyShapeStyle(.separator),
                            lineWidth: contrast == .increased ? 1 : 0.5
                        )
                }
                .contentShape(.circle)
                .padding(6)
                .opacity(showsCloseButton ? 1 : 0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: showsCloseButton)
                .keyboardShortcut(model.allowsCardCancelShortcut ? .cancelAction : nil)
                .help(model.phase.isExporting ? "Close or hide export (Esc)" : "Close (Esc)")
        }
        .clipShape(.rect(cornerRadius: 10))
        .onDrag {
            NSItemProvider(contentsOf: model.masterVideoURL) ?? NSItemProvider()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recording preview, \(model.formattedDuration)")
        .accessibilityHint("Drag to move the recording file into another app.")
        .onDisappear {
            player?.pause()
            player = nil
        }
    }

    private func scrub(to location: CGPoint?, width: CGFloat) {
        guard let location, width > 0, model.durationSeconds > 0 else {
            scrubFraction = nil
            return
        }
        let fraction = min(max(location.x / width, 0), 1)
        scrubFraction = fraction
        let player = player ?? makePlayer()
        let time = CMTime(seconds: fraction * model.durationSeconds, preferredTimescale: 600)
        let tolerance = CMTime(value: 1, timescale: 20)
        player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance)
    }

    private func makePlayer() -> AVPlayer {
        let player = AVPlayer(url: model.masterVideoURL)
        player.isMuted = true
        player.actionAtItemEnd = .pause
        self.player = player
        return player
    }
}
