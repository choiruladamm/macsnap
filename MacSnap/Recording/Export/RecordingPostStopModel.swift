import AVFoundation
import AppKit
import Foundation
import Observation

/// View model managing post-recording auto-zoom export state, progress, cancellation, and file actions.
@Observable
final class RecordingPostStopModel {
    let masterVideoURL: URL
    let eventLogURL: URL
    let durationSeconds: Double
    let detectedSegmentCount: Int

    var codec: RecordingExportCodec
    var resolution: RecordingExportResolution
    var frameStyleEnabled: Bool
    private(set) var phase: RecordingPostStopPhase = .ready
    private(set) var thumbnail: NSImage?

    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var thumbnailTask: Task<Void, Never>?
    @ObservationIgnored private let onOpenEditor: (URL) -> Void
    @ObservationIgnored private let onDismiss: () -> Void

    init(
        masterVideoURL: URL,
        eventLog: RecordingEventLog?,
        defaultConfig: RecordingExportConfig = AppPreferences.recordingExportConfig,
        onOpenEditor: @escaping (URL) -> Void = { RecordingEditorCoordinator.shared.open(masterVideoURL: $0) },
        onDismiss: @escaping () -> Void
    ) {
        self.masterVideoURL = masterVideoURL
        self.eventLogURL = RecordingFileNaming.eventsSidecarURL(for: masterVideoURL)
        self.durationSeconds = eventLog?.video.duration ?? 0.0
        self.codec = defaultConfig.codec
        self.resolution = defaultConfig.resolution
        self.frameStyleEnabled = defaultConfig.frameStyle.isEnabled
        if let eventLog {
            self.detectedSegmentCount = ZoomPlanner.plan(log: eventLog, config: defaultConfig.plannerConfig).count
        } else {
            self.detectedSegmentCount = 0
        }
        self.onOpenEditor = onOpenEditor
        self.onDismiss = onDismiss
    }

    var recordingTitle: String {
        masterVideoURL.deletingPathExtension().lastPathComponent
    }

    var formattedDuration: String {
        RecordingCoordinator.formatElapsedTime(seconds: Int(durationSeconds.rounded()))
    }

    var zoomSummaryText: String {
        if detectedSegmentCount == 1 {
            "1 auto-zoom moment"
        } else if detectedSegmentCount > 1 {
            "\(detectedSegmentCount) auto-zoom moments"
        } else {
            "Cursor redraw only"
        }
    }

    func loadThumbnail() {
        guard thumbnailTask == nil, thumbnail == nil else { return }
        let url = masterVideoURL
        thumbnailTask = Task { @concurrent [weak self] in
            let cgImage = await Self.generateFirstFrame(url: url)
            guard !Task.isCancelled, let cgImage else { return }
            await MainActor.run {
                self?.thumbnail = NSImage(cgImage: cgImage, size: NSSize(width: 96, height: 60))
            }
        }
    }

    func startExport() {
        guard !phase.isExporting else { return }

        var config = AppPreferences.recordingExportConfig
        config.codec = codec
        config.resolution = resolution
        config.frameStyle = frameStyleEnabled ? .framedDefault : .none

        let masterURL = masterVideoURL
        let sidecarURL = eventLogURL
        let reportProgress: @Sendable (Double) -> Void = { [weak self] progress in
            Task { @MainActor in
                guard let self, self.phase.isExporting else { return }
                self.phase = .exporting(progress: progress)
            }
        }
        phase = .exporting(progress: 0.0)

        exportTask?.cancel()
        exportTask = Task { @concurrent [weak self] in
            do {
                let result = try await RecordingExporter.export(
                    masterVideoURL: masterURL,
                    eventLogURL: sidecarURL,
                    config: config,
                    onProgress: reportProgress
                )
                await MainActor.run {
                    guard let self else { return }
                    self.phase = .completed(result)
                    self.exportTask = nil
                    NotificationCenter.default.post(
                        name: RecordingCoordinator.didFinishRecordingNotification,
                        object: result.outputURL
                    )
                    if AppPreferences.showCaptureNotification {
                        Notifier.post(
                            "Auto-zoom export ready",
                            body: result.outputURL.lastPathComponent
                        )
                    }
                }
            } catch is CancellationError {
                await MainActor.run {
                    self?.phase = .ready
                    self?.exportTask = nil
                }
            } catch RecordingExportError.cancelled {
                await MainActor.run {
                    self?.phase = .ready
                    self?.exportTask = nil
                }
            } catch {
                await MainActor.run {
                    self?.phase = .failed(error.localizedDescription)
                    self?.exportTask = nil
                }
            }
        }
    }

    func cancelExport() {
        exportTask?.cancel()
        exportTask = nil
        if phase.isExporting {
            phase = .ready
        }
    }

    func keepOriginal() {
        cancelExport()
        thumbnailTask?.cancel()
        onDismiss()
    }

    func openInEditor() {
        let targetURL = masterVideoURL
        cancelExport()
        thumbnailTask?.cancel()
        onDismiss()
        onOpenEditor(targetURL)
    }

    func dismiss() {
        cancelExport()
        thumbnailTask?.cancel()
        onDismiss()
    }

    func revealExported() {
        guard case let .completed(result) = phase else { return }
        NSWorkspace.shared.activateFileViewerSelecting([result.outputURL])
    }

    func openExported() {
        guard case let .completed(result) = phase else { return }
        NSWorkspace.shared.open(result.outputURL)
    }

    func revealOriginal() {
        NSWorkspace.shared.activateFileViewerSelecting([masterVideoURL])
    }

    @concurrent
    private static func generateFirstFrame(url: URL) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 160)
        return try? await generator.image(at: .zero).image
    }
}
