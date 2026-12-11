import AppKit
import SwiftUI

/// Multi-track timeline displaying a time ruler, thumbnail strip with trim handles,
/// audio waveform track, interactive zoom segment track, and draggable playhead.
///
/// The tracks share one horizontally scrolling content area of width `viewport × model.timelineZoom`,
/// so every track maps time through the same `tracksWidth` and stays aligned at every zoom level.
struct RecordingTimelineView: View {
    let model: RecordingEditorModel
    let onFocusWorkspace: () -> Void

    init(model: RecordingEditorModel, onFocusWorkspace: @escaping () -> Void = {}) {
        self.model = model
        self.onFocusWorkspace = onFocusWorkspace
    }

    /// Zoomed content width shared by every track (equals the viewport width at Fit).
    @State private var tracksWidth = 0.0
    @State private var snapGuideTime: Double?
    @State private var scrollPosition = ScrollPosition(edge: .leading)
    @State private var scrollState = RecordingTimelineScrollState()
    @State private var visibleWindow = RecordingTimelineVisibleWindow()
    @State private var frameCache = RecordingTimelineFrameCache()

    private static let labelColumnWidth = 88.0
    private static let rulerHeight = 22.0
    private static let videoTrackHeight = 48.0
    private static let audioTrackHeight = 28.0
    private static let zoomTrackHeight = 34.0
    private static let totalTracksHeight = rulerHeight + videoTrackHeight + audioTrackHeight + zoomTrackHeight + 18.0
    /// Pointer distance within which drags snap to the playhead, trim, and segment edges.
    static let snapThresholdPoints = 8.0

    var body: some View {
        #if MACSNAP_RENDER_METRICS
        let _ = RecordingEditorRenderMetrics.timelineBody += 1
        #endif
        let zoom = model.timelineZoom
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                // Track headers column
                VStack(spacing: 6) {
                    RecordingTimelineZoomControlsView(model: model, onFocusWorkspace: onFocusWorkspace)
                        .frame(height: Self.rulerHeight)

                    trackHeader(title: "Video", systemImage: "film", height: Self.videoTrackHeight)
                    trackHeader(title: "Audio", systemImage: "waveform", height: Self.audioTrackHeight)
                    trackHeader(title: "Zoom", systemImage: "magnifyingglass", height: Self.zoomTrackHeight)
                }
                .frame(width: Self.labelColumnWidth)
                .padding(.trailing, 8)

                // Interactive timeline tracks area, scrolled horizontally when zoomed in.
                ScrollView(.horizontal) {
                    tracks
                        .containerRelativeFrame(.horizontal) { length, _ in length * zoom }
                        .onGeometryChange(for: Double.self) { proxy in
                            max(0.0, Double(proxy.size.width))
                        } action: { width in
                            tracksWidth = width
                        }
                        .overlay(alignment: .topLeading) {
                            if tracksWidth > 1 {
                                snapGuideOverlay
                                RecordingTimelinePlayheadView(
                                    model: model,
                                    tracksWidth: tracksWidth,
                                    totalHeight: Self.totalTracksHeight,
                                    onTimeChange: followPlayhead
                                )
                            }
                        }
                }
                .scrollIndicators(zoom > 1.001 ? .automatic : .never)
                .scrollPosition($scrollPosition)
                .onScrollGeometryChange(for: CGRect.self) { geometry in
                    CGRect(origin: geometry.contentOffset, size: geometry.containerSize)
                } action: { _, visible in
                    scrollState.offset = Double(visible.minX)
                    scrollState.viewportWidth = Double(visible.width)
                    visibleWindow.update(offset: scrollState.offset, viewportWidth: scrollState.viewportWidth)
                }
                .onScrollPhaseChange { _, phase in
                    // Interacting / decelerating are user scrolls (trackpad, wheel, scroller); programmatic
                    // `scrollTo` never enters them. Suspend playhead follow so playback doesn't undo it,
                    // and only let a visible playhead resume it after the scroll goes idle.
                    if phase == .interacting || phase == .decelerating {
                        scrollState.follow.userScrollBegan()
                    } else if phase == .idle {
                        scrollState.follow.userScrollEnded()
                    }
                }
                .onChange(of: zoom) { oldZoom, newZoom in
                    reanchor(fromZoom: oldZoom, toZoom: newZoom)
                }
                .onChange(of: model.isPlaying) { _, isPlaying in
                    if isPlaying {
                        scrollState.follow.playbackDidStart()
                    }
                }
                .simultaneousGesture(pinchGesture)
                .overlay(alignment: .bottom) {
                    // Pinned to the viewport (not the zoomed content) so it stays visible at any zoom.
                    if !model.hasZoomSegments {
                        Text("No zoom segments yet — press Add Zoom or \(RecordingEditorModel.autoDetectTitle)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity)
                            .frame(height: Self.zoomTrackHeight)
                            .allowsHitTesting(false)
                    }
                }
                .onDisappear {
                    frameCache.cancelAll()
                }
            }
        }
        .padding(12)
        .background(.regularMaterial, in: .rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.separator, lineWidth: 1)
        }
    }

    private var tracks: some View {
        VStack(spacing: 6) {
            RecordingTimelineRulerView(
                model: model,
                tracksWidth: tracksWidth,
                visibleWindow: visibleWindow,
                height: Self.rulerHeight,
                onFocusWorkspace: onFocusWorkspace
            )
            RecordingTimelineVideoStripView(
                model: model,
                tracksWidth: tracksWidth,
                visibleWindow: visibleWindow,
                frameCache: frameCache,
                height: Self.videoTrackHeight,
                onFocusWorkspace: onFocusWorkspace,
                onUpdateSnapGuide: updateSnapGuide
            )
            RecordingTimelineAudioWaveformView(
                model: model,
                tracksWidth: tracksWidth,
                visibleWindow: visibleWindow,
                height: Self.audioTrackHeight,
                onFocusWorkspace: onFocusWorkspace
            )
            RecordingTimelineZoomTrackView(
                model: model,
                tracksWidth: tracksWidth,
                height: Self.zoomTrackHeight,
                onFocusWorkspace: onFocusWorkspace,
                onUpdateSnapGuide: updateSnapGuide
            )
        }
    }

    private func trackHeader(title: String, systemImage: String, height: Double) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .frame(height: height)
    }

    /// Pinch zooms around the point under the fingers.
    private var pinchGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if scrollState.pinchAnchor == nil {
                    let viewportX = Double(value.startLocation.x)
                    scrollState.pinchAnchor = RecordingTimelineScrollState.PinchAnchor(
                        time: RecordingTimelineZoomGeometry.time(
                            forX: scrollState.offset + viewportX,
                            totalDuration: model.totalDuration,
                            contentWidth: tracksWidth
                        ),
                        viewportX: viewportX,
                        startZoom: model.timelineZoom
                    )
                }
                if let anchor = scrollState.pinchAnchor {
                    model.setTimelineZoom(anchor.startZoom * Double(value.magnification))
                }
            }
            .onEnded { _ in
                scrollState.pinchAnchor = nil
            }
    }

    /// Keeps the pinch point, else a visible playhead, else the viewport centre fixed while zooming.
    private func reanchor(fromZoom oldZoom: Double, toZoom newZoom: Double) {
        let viewportWidth = scrollState.viewportWidth
        let duration = model.totalDuration
        guard viewportWidth > 1, duration > 0 else { return }
        let oldContentWidth = RecordingTimelineZoomGeometry.contentWidth(viewportWidth: viewportWidth, zoom: oldZoom)
        let newContentWidth = RecordingTimelineZoomGeometry.contentWidth(viewportWidth: viewportWidth, zoom: newZoom)

        let anchorTime: Double
        let anchorViewportX: Double
        if let pinch = scrollState.pinchAnchor {
            anchorTime = pinch.time
            anchorViewportX = pinch.viewportX
        } else {
            let playheadViewportX = RecordingTimelineZoomGeometry.x(
                forTime: model.currentTime,
                totalDuration: duration,
                contentWidth: oldContentWidth
            ) - scrollState.offset
            if playheadViewportX >= 0, playheadViewportX <= viewportWidth {
                anchorTime = model.currentTime
                anchorViewportX = playheadViewportX
            } else {
                anchorViewportX = viewportWidth * 0.5
                anchorTime = RecordingTimelineZoomGeometry.time(
                    forX: scrollState.offset + anchorViewportX,
                    totalDuration: duration,
                    contentWidth: oldContentWidth
                )
            }
        }
        scrollTo(RecordingTimelineZoomGeometry.offset(
            keeping: anchorTime,
            atViewportX: anchorViewportX,
            totalDuration: duration,
            contentWidth: newContentWidth,
            viewportWidth: viewportWidth
        ))
    }

    /// Pages the zoomed timeline when the playhead leaves the visible window (playback or keyboard
    /// stepping). Skipped while a mouse button is held so scrubbing past the edge doesn't run away.
    private func followPlayhead(_ time: Double) {
        guard tracksWidth > scrollState.viewportWidth + 0.5,
              model.isPlaying || NSEvent.pressedMouseButtons == 0 else { return }
        if let offset = scrollState.follow.offset(
            forPlayheadTime: time,
            isPlaying: model.isPlaying,
            totalDuration: model.totalDuration,
            offset: scrollState.offset,
            viewportWidth: scrollState.viewportWidth,
            contentWidth: tracksWidth
        ) {
            scrollTo(offset)
        }
    }

    private func scrollTo(_ offset: Double) {
        scrollState.offset = offset
        visibleWindow.update(offset: offset, viewportWidth: scrollState.viewportWidth)
        scrollPosition.scrollTo(x: offset)
    }

    /// Shows the snap guide and plays a light alignment haptic each time a new target engages.
    private func updateSnapGuide(_ target: Double?) {
        if let target, target != snapGuideTime {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        if snapGuideTime != target {
            snapGuideTime = target
        }
    }

    @ViewBuilder
    private var snapGuideOverlay: some View {
        if let snapGuideTime {
            Rectangle()
                .fill(Color.orange)
                .frame(width: 1, height: Self.totalTracksHeight)
                .offset(x: RecordingTimelineZoomGeometry.x(
                    forTime: snapGuideTime,
                    totalDuration: model.totalDuration,
                    contentWidth: tracksWidth
                ))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
