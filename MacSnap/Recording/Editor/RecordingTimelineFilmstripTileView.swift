import CoreGraphics
import SwiftUI

/// One filmstrip tile. Reads the lazily decoded frame in its own body, so a landing frame re-renders the
/// visible tiles (they share the cache's `revision`) rather than the filmstrip or timeline. Falls back to
/// the nearest base thumbnail as an instant placeholder.
struct RecordingTimelineFilmstripTileView: View {
    let frameCache: RecordingTimelineFrameCache
    let frameTime: Double
    let usesDecodedFrame: Bool
    let placeholder: CGImage

    var body: some View {
        let image = (usesDecodedFrame ? frameCache.image(at: frameTime) : nil) ?? placeholder
        Color.clear
            .overlay {
                Image(decorative: image, scale: 1.0)
                    .resizable()
                    .scaledToFill()
            }
            .clipped()
    }
}
