import SwiftUI

/// Draws a track as equal tiles across the zoomed content width but only creates the tiles that intersect
/// the visible window, so a timeline hundreds of thousands of points wide still holds just a few tiles.
/// Re-evaluates only when the visible window crosses a tile quantum, not on every scroll tick or frame.
struct RecordingTimelineTiledTrack<Tile: View>: View {
    let window: RecordingTimelineVisibleWindow
    let contentWidth: Double
    let maxTileWidth: Double
    let height: Double
    /// Called with the built tile indices (plus tile count) whenever they change, e.g. to load frames lazily.
    var onVisibleTilesChange: ((_ visible: Range<Int>, _ tileCount: Int) -> Void)?
    @ViewBuilder let tile: (_ index: Int, _ tileMinX: Double, _ tileWidth: Double, _ tileCount: Int) -> Tile

    var body: some View {
        let tiles = RecordingTimelineZoomGeometry.tiles(contentWidth: contentWidth, maxTileWidth: maxTileWidth)
        let visible = RecordingTimelineZoomGeometry.visibleTileRange(
            tileCount: tiles.count,
            tileWidth: tiles.width,
            windowMinX: window.minX,
            windowMaxX: window.maxX
        )
        ZStack(alignment: .topLeading) {
            ForEach(visible, id: \.self) { index in
                let tileMinX = Double(index) * tiles.width
                tile(index, tileMinX, tiles.width, tiles.count)
                    .frame(width: tiles.width, height: height)
                    .offset(x: tileMinX)
            }
        }
        .frame(width: max(0, contentWidth), height: height, alignment: .topLeading)
        .onChange(of: VisibleTiles(range: visible, count: tiles.count), initial: true) { _, next in
            onVisibleTilesChange?(next.range, next.count)
        }
    }

    private struct VisibleTiles: Equatable {
        let range: Range<Int>
        let count: Int
    }
}
