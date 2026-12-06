import AVFoundation
import SwiftUI

/// Card preview: first frame at rest, muted scrubbing as the pointer moves across it, a duration
/// badge, and drag-out of the recording file (to Finder, Mail, Slack…).
struct RecordingPostStopPreview: View {
    let model: RecordingPostStopModel
    /// Close button shows while the pointer is over the card (always with VoiceOver).
    let showsCloseButton: Bool
    var tracksPointer = true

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
            }

            if let player, scrubFraction != nil {
                RecordingPlayerRepresentable(player: player)
                    .allowsHitTesting(false)
            }
        }
        .aspectRatio(model.videoAspectRatio, contentMode: .fit)
        .overlay(alignment: .bottomTrailing) {
            Text(model.formattedDuration)
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.black.opacity(0.6), in: .capsule)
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
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .background(.regularMaterial, in: .circle)
                .contentShape(.circle)
                .padding(6)
                .opacity(showsCloseButton ? 1 : 0)
                .keyboardShortcut(model.phase.isExporting ? nil : .cancelAction)
                .help("Close (Esc)")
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
