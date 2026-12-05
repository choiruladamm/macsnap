import SwiftUI

/// Modal export sheet for exporting the edited recording as MP4 (H.264/HEVC) or Animated GIF.
struct RecordingExportSheetView: View {
    @Bindable var model: RecordingEditorModel
    @Environment(\.dismiss) private var dismiss

    @State private var codecDraft: RecordingExportCodec = .h264
    @State private var resolutionDraft: RecordingExportResolution = .source
    @State private var gifWidthDraft = RecordingGIFExportConfig.default.maxWidth
    @State private var gifFPSDraft = RecordingGIFExportConfig.default.frameRate
    @State private var isSyncing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Export Recording", systemImage: "square.and.arrow.up")
                    .font(.headline)
                Spacer()
                Button("Close", systemImage: "xmark") {
                    model.cancelExport()
                    model.resetExportPhase()
                    dismiss()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }

            Divider()

            switch model.exportPhase {
            case .idle:
                configurationContent
            case let .exporting(progress, format):
                exportingContent(progress: progress, format: format)
            case let .completed(result, format):
                completedContent(result: result, format: format)
            case let .eventLogError(message):
                eventLogErrorContent(message: message)
            case let .failed(message):
                failedContent(message: message)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear(perform: syncFromModel)
        .onChange(of: codecDraft) { _, next in
            guard !isSyncing else { return }
            model.setExportCodec(next)
        }
        .onChange(of: resolutionDraft) { _, next in
            guard !isSyncing else { return }
            model.setExportResolution(next)
        }
        .onChange(of: gifWidthDraft) { _, next in
            guard !isSyncing else { return }
            model.setGIFMaxWidth(next)
        }
        .onChange(of: gifFPSDraft) { _, next in
            guard !isSyncing else { return }
            model.setGIFFrameRate(next)
        }
    }

    private var configurationContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Format", selection: $model.exportFormat) {
                ForEach(RecordingExportFormat.allCases) { format in
                    Text(format.title).tag(format)
                }
            }
            .pickerStyle(.segmented)

            switch model.exportFormat {
            case .mp4:
                mp4Options
            case .gif:
                gifOptions
            }

            Divider()

            summaryRows

            if let eventLogError = model.eventLogErrorMessage {
                Label(
                    "Cursor and zoom data couldn’t be read (\(eventLogError)).",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            } else if model.isEventLogMissing {
                Label(
                    "Cursor and zoom data wasn’t found — export will omit cursor redraw and auto-zoom.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("Original master and event log are never modified.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                Button("Export \(model.exportFormat.shortTitle)") {
                    model.startExport()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(model.isExportBlocked)
            }
        }
    }

    private var mp4Options: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Codec")
                    .font(.callout)
                Spacer()
                Picker("Codec", selection: $codecDraft) {
                    ForEach(RecordingExportCodec.allCases) { codec in
                        Text(codec.title).tag(codec)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 180)
            }

            HStack {
                Text("Resolution")
                    .font(.callout)
                Spacer()
                Picker("Resolution", selection: $resolutionDraft) {
                    ForEach(RecordingExportResolution.allCases) { res in
                        Text(res.title).tag(res)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 180)
            }
        }
    }

    private var gifOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Max Width")
                    .font(.callout)
                Spacer()
                Picker("Max Width", selection: $gifWidthDraft) {
                    ForEach(RecordingGIFExportConfig.widthPresets, id: \.self) { width in
                        Text("\(width) px").tag(width)
                    }
                }
                .labelsHidden()
                .frame(width: 140)
            }

            HStack {
                Text("Frame Rate")
                    .font(.callout)
                Spacer()
                Picker("Frame Rate", selection: $gifFPSDraft) {
                    ForEach(RecordingGIFExportConfig.frameRatePresets, id: \.self) { fps in
                        Text("\(fps) fps").tag(fps)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }

            if model.exceedsGIFDurationCap {
                Label(
                    "Clip exceeds the \(Int(model.gifMaxDurationSeconds.rounded(.down))) s maximum for GIF export at \(model.project.gifConfig.clampedFrameRate) fps. Trim the clip shorter or lower the frame rate.",
                    systemImage: "exclamationmark.octagon.fill"
                )
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            } else if model.isGIFClipLong {
                Label(
                    "Long clips produce large GIFs. Trim under 15 s for best file size.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var summaryRows: some View {
        let size = model.exportFormat == .mp4
            ? model.project.exportResolution.outputSize(for: model.sourceSize)
            : model.gifOutputSize

        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Output Dimensions")
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(Int(size.width))×\(Int(size.height))")
                    .monospacedDigit()
            }
            HStack {
                Text("Duration")
                    .foregroundStyle(.secondary)
                Spacer()
                Text(RecordingTransportBarView.formatTimecode(model.trimmedDuration))
                    .monospacedDigit()
            }
            if model.exportFormat == .gif {
                HStack {
                    Text("Estimated Frames")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(model.estimatedGIFFrameCount, format: .number)
                        .monospacedDigit()
                }
            }
        }
        .font(.caption)
    }

    private func exportingContent(progress: Double, format: RecordingExportFormat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Exporting \(format.title)…")
                    .font(.callout)
                Spacer()
                Text(progress, format: .percent.precision(.fractionLength(0)))
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            ProgressView(value: progress, total: 1.0)

            HStack {
                Text("Rendering edited zoom, cursor, and trim range")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel, action: model.cancelExport)
            }
        }
    }

    private func completedContent(result: RecordingExportResult, format: RecordingExportFormat) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(format.shortTitle) Export Complete")
                        .font(.callout.weight(.medium))
                    Text(result.outputURL.lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } icon: {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }

            if let warning = result.warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button("Reveal in Finder", systemImage: "folder", action: model.revealExportedResult)
                Button("Open", systemImage: "play.fill", action: model.openExportedResult)
                Spacer()
                Button("Done") {
                    model.resetExportPhase()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func eventLogErrorContent(message: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Cursor and zoom data couldn’t be read — export without them?")
                        .font(.callout.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("The raw recording does not include a system cursor.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }

            HStack {
                Button("Back") {
                    model.resetExportPhase()
                }
                Spacer()
                Button("Export Without Them") {
                    model.startExport(allowWithoutEventLog: true)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func failedContent(message: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Back") {
                    model.resetExportPhase()
                }
                Spacer()
                Button("Try Again") {
                    model.startExport()
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func syncFromModel() {
        isSyncing = true
        defer { isSyncing = false }
        codecDraft = model.project.exportCodec
        resolutionDraft = model.project.exportResolution
        gifWidthDraft = model.project.gifConfig.maxWidth
        gifFPSDraft = model.project.gifConfig.frameRate
    }
}
