import Foundation

/// Pure geometry for the zoomable editor timeline: zoom limits, time ↔ x mapping over the
/// zoomed content width, scroll anchoring, playhead follow paging, ruler ticks, and trim handles.
///
/// Every timeline track (ruler, filmstrip, waveform, zoom track, playhead, trim handles) lays out
/// in the same content coordinate space of width `viewportWidth * zoom`, so they stay aligned at
/// every zoom level as long as they all map through this type.
nonisolated enum RecordingTimelineZoomGeometry {
    /// Narrowest time span the viewport can show; at a ~800 pt viewport this is ~13 pt per 60 fps frame.
    static let minVisibleDuration = 1.0
    /// Multiplier applied by one ⌘+ / ⌘− step.
    static let zoomStepFactor = 2.0
    /// Width of each trim handle grip.
    static let trimHandleWidth = 12.0
    /// Minimum horizontal spacing between labelled ruler ticks.
    static let minRulerTickSpacing = 95.0
    static let rulerTickSteps: [Double] = [0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800, 3600]

    // MARK: Zoom

    /// Largest zoom factor for `totalDuration`: the viewport never shows less than `minVisibleDuration`.
    static func maxZoom(totalDuration: Double) -> Double {
        guard totalDuration.isFinite, totalDuration > minVisibleDuration else { return 1.0 }
        return totalDuration / minVisibleDuration
    }

    static func clampedZoom(_ zoom: Double, totalDuration: Double) -> Double {
        guard zoom.isFinite else { return 1.0 }
        return min(max(1.0, zoom), maxZoom(totalDuration: totalDuration))
    }

    static func contentWidth(viewportWidth: Double, zoom: Double) -> Double {
        guard viewportWidth.isFinite, viewportWidth > 0, zoom.isFinite else { return 0 }
        return viewportWidth * max(1.0, zoom)
    }

    // MARK: Time ↔ x

    static func x(forTime time: Double, totalDuration: Double, contentWidth: Double) -> Double {
        guard totalDuration.isFinite, totalDuration > 0, contentWidth.isFinite, contentWidth > 0,
              time.isFinite else { return 0 }
        return min(max(time, 0.0), totalDuration) / totalDuration * contentWidth
    }

    static func time(forX x: Double, totalDuration: Double, contentWidth: Double) -> Double {
        guard totalDuration.isFinite, totalDuration > 0, contentWidth.isFinite, contentWidth > 0,
              x.isFinite else { return 0 }
        return min(max(x / contentWidth, 0.0), 1.0) * totalDuration
    }

    // MARK: Scrolling

    static func clampedOffset(_ offset: Double, viewportWidth: Double, contentWidth: Double) -> Double {
        let maxOffset = max(0.0, contentWidth - viewportWidth)
        guard offset.isFinite else { return 0 }
        return min(max(0.0, offset), maxOffset)
    }

    /// Scroll offset that keeps `time` at `viewportX` inside the viewport (zoom anchoring).
    static func offset(
        keeping time: Double,
        atViewportX viewportX: Double,
        totalDuration: Double,
        contentWidth: Double,
        viewportWidth: Double
    ) -> Double {
        let contentX = x(forTime: time, totalDuration: totalDuration, contentWidth: contentWidth)
        return clampedOffset(contentX - viewportX, viewportWidth: viewportWidth, contentWidth: contentWidth)
    }

    /// New scroll offset when the playhead at `playheadX` has left the visible window, or `nil` when it is
    /// still visible. Pages so the playhead lands near the leading edge, so playback scrolls once per page
    /// instead of every frame.
    static func followOffset(
        playheadX: Double,
        offset: Double,
        viewportWidth: Double,
        contentWidth: Double
    ) -> Double? {
        guard viewportWidth > 1, contentWidth > viewportWidth + 0.5, playheadX.isFinite else { return nil }
        let margin = min(24.0, viewportWidth * 0.1)
        guard playheadX < offset || playheadX > offset + viewportWidth - margin else { return nil }
        let target = clampedOffset(playheadX - viewportWidth * 0.1, viewportWidth: viewportWidth, contentWidth: contentWidth)
        return abs(target - offset) > 0.5 ? target : nil
    }

    // MARK: Ruler

    /// Labelled tick interval (seconds) so ticks sit at least `minRulerTickSpacing` points apart.
    static func rulerTickInterval(totalDuration: Double, contentWidth: Double) -> Double {
        guard totalDuration.isFinite, totalDuration > 0, contentWidth.isFinite, contentWidth > 0 else {
            return rulerTickSteps.last ?? 60
        }
        let rawStep = minRulerTickSpacing / (contentWidth / totalDuration)
        return rulerTickSteps.first { $0 >= rawStep } ?? (rulerTickSteps.last ?? 60)
    }

    /// Splits `contentWidth` into equal tiles no wider than `maxTileWidth`, so long zoomed tracks draw lazily
    /// in small canvases instead of one huge one.
    static func tiles(contentWidth: Double, maxTileWidth: Double) -> (count: Int, width: Double) {
        guard contentWidth.isFinite, contentWidth > 0, maxTileWidth > 0 else { return (0, 0) }
        let count = max(1, Int((contentWidth / maxTileWidth).rounded(.up)))
        return (count, contentWidth / Double(count))
    }

    /// Indices of the tiles intersecting `windowMinX ..< windowMaxX`. A window with no width yet
    /// (before the first scroll geometry) falls back to the leading tiles that fit 2048 pt.
    static func visibleTileRange(tileCount: Int, tileWidth: Double, windowMinX: Double, windowMaxX: Double) -> Range<Int> {
        guard tileCount > 0, tileWidth > 0 else { return 0..<0 }
        let minX = windowMaxX > windowMinX ? max(0, windowMinX) : 0
        let maxX = windowMaxX > windowMinX ? windowMaxX : 2048
        let first = min(tileCount, max(0, Int((minX / tileWidth).rounded(.down))))
        let last = min(tileCount, max(first, Int((maxX / tileWidth).rounded(.up))))
        return first..<last
    }

    // MARK: Filmstrip

    /// Filmstrip tile width: about one 16:9 frame of the track height, but never narrower than the Fit
    /// viewport split across the base thumbnails, so Fit shows each base thumbnail at most once.
    static func filmstripMaxTileWidth(trackHeight: Double, viewportWidth: Double, thumbnailCount: Int) -> Double {
        let frameWidth = max(1.0, trackHeight * 16.0 / 9.0)
        guard thumbnailCount > 0, viewportWidth.isFinite, viewportWidth > 0 else { return frameWidth }
        return max(frameWidth, viewportWidth / Double(thumbnailCount))
    }

    /// True once tiles outnumber the base thumbnails, i.e. neighbouring tiles would repeat a frame.
    static func needsDenseFilmstripFrames(tileCount: Int, thumbnailCount: Int) -> Bool {
        thumbnailCount > 0 && tileCount > thumbnailCount
    }

    /// Source time a filmstrip tile shows: the middle of the time span it covers.
    static func filmstripFrameTime(tileIndex: Int, tileCount: Int, totalDuration: Double) -> Double {
        guard tileCount > 0, totalDuration.isFinite, totalDuration > 0 else { return 0 }
        return (Double(tileIndex) + 0.5) / Double(tileCount) * totalDuration
    }

    // MARK: Trim handles

    nonisolated struct TrimHandleLayout: Equatable, Sendable {
        /// Leading edge of the start handle; it spans `startMinX ..< startMinX + width`.
        let startMinX: Double
        /// Leading edge of the end handle; it spans `endMinX ..< endMinX + width`.
        let endMinX: Double
        let width: Double

        var startMaxX: Double { startMinX + width }
        var endMaxX: Double { endMinX + width }
    }

    /// Places the trim handles just outside the trimmed range (start handle ends at `startX`, end handle
    /// begins at `endX`), clamped into the track. When the range is narrower than the handles, or a handle
    /// is pushed in from a track edge, the other handle moves aside so they never overlap and both stay
    /// grabbable. Only a track narrower than two handles splits the width between them.
    static func trimHandleLayout(
        startX: Double,
        endX: Double,
        trackWidth: Double,
        handleWidth: Double = trimHandleWidth
    ) -> TrimHandleLayout {
        guard trackWidth.isFinite, trackWidth > 0, handleWidth > 0 else {
            return TrimHandleLayout(startMinX: 0, endMinX: 0, width: 0)
        }
        guard trackWidth >= handleWidth * 2 else {
            let half = trackWidth * 0.5
            return TrimHandleLayout(startMinX: 0, endMinX: half, width: half)
        }
        let safeStart = startX.isFinite ? min(max(0, startX), trackWidth) : 0
        let safeEnd = endX.isFinite ? min(max(safeStart, endX), trackWidth) : trackWidth

        var startMinX = safeStart - handleWidth
        var endMinX = safeEnd
        // Keep the start handle inside the track's leading edge and leave room for the end handle.
        startMinX = min(max(0, startMinX), trackWidth - handleWidth * 2)
        // End handle sits after the start handle and inside the trailing edge.
        endMinX = min(max(endMinX, startMinX + handleWidth), trackWidth - handleWidth)
        return TrimHandleLayout(startMinX: startMinX, endMinX: endMinX, width: handleWidth)
    }
}
