import SwiftUI

/// Timeline time ruler with adaptive tick marks and scrub gesture. Does not read `model.currentTime`
/// or `model.project` in `body`, avoiding invalidation during playback and segment drags.
struct RecordingTimelineRulerView: View {
    let model: RecordingEditorModel
    let tracksWidth: Double
    let visibleWindow: RecordingTimelineVisibleWindow
    let height: Double
    let onFocusWorkspace: () -> Void

    private var totalDuration: Double {
        max(0.001, model.totalDuration)
    }

    var body: some View {
        #if MACSNAP_RENDER_METRICS
        let _ = RecordingEditorRenderMetrics.timelineRulerBody += 1
        #endif
        let tickInterval = RecordingTimelineZoomGeometry.rulerTickInterval(
            totalDuration: totalDuration,
            contentWidth: tracksWidth
        )
        let contentWidth = tracksWidth
        let duration = totalDuration

        // Tiled: a zoomed-in ruler can be hundreds of thousands of points wide, so only the tiles
        // near the visible window are created and drawn.
        RecordingTimelineTiledTrack(
            window: visibleWindow,
            contentWidth: contentWidth,
            maxTileWidth: Self.maxTileWidth,
            height: height
        ) { _, tileMinX, _, _ in
                Canvas { context, size in
                    Self.drawTicks(
                        in: &context,
                        size: size,
                        tileMinX: tileMinX,
                        contentWidth: contentWidth,
                        totalDuration: duration,
                        tickInterval: tickInterval
                    )
                }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .leading)
        .clipped()
        .contentShape(.rect)
        .gesture(scrubGesture)
        .modifier(RecordingTimelineScrubberAccessibilityModifier(model: model))
    }

    private var scrubGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                onFocusWorkspace()
                model.pause()
                seekToX(Double(value.location.x))
            }
            .onEnded { value in
                seekToX(Double(value.location.x), exact: true)
            }
    }

    private func seekToX(_ x: Double, exact: Bool = false) {
        guard tracksWidth > 1 else { return }
        model.seek(
            to: RecordingTimelineZoomGeometry.time(forX: x, totalDuration: totalDuration, contentWidth: tracksWidth),
            exact: exact
        )
    }

    private static let maxTileWidth = 512.0
    /// Labels can overhang the next tile by about this much, so each tile also draws its neighbour's labels.
    private static let labelOverhang = 64.0

    private static func drawTicks(
        in context: inout GraphicsContext,
        size: CGSize,
        tileMinX: Double,
        contentWidth: Double,
        totalDuration: Double,
        tickInterval: Double
    ) {
        guard contentWidth > 1, totalDuration > 0, tickInterval > 0 else { return }
        let pointsPerTick = tickInterval / totalDuration * contentWidth
        let tileMaxX = tileMinX + Double(size.width)
        var index = max(0, Int(((tileMinX - labelOverhang) / pointsPerTick).rounded(.down)))
        while true {
            let seconds = Double(index) * tickInterval
            guard seconds <= totalDuration + 0.001 else { break }
            let x = RecordingTimelineZoomGeometry.x(forTime: seconds, totalDuration: totalDuration, contentWidth: contentWidth)
            guard x <= tileMaxX else { break }
            let localX = x - tileMinX
            let tick = CGRect(x: localX, y: Double(size.height) - 7, width: 1, height: 7)
            context.fill(Path(tick), with: .color(.secondary.opacity(0.45)))
            if x < contentWidth - 36 {
                let label = Text(RecordingTransportBarView.formatTimecode(seconds))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                context.draw(label, at: CGPoint(x: localX + 3, y: Double(size.height) - 8), anchor: .bottomLeading)
            }
            index += 1
        }
    }
}
