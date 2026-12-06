import SwiftUI

/// Modal export sheet for exporting the edited recording as MP4 (H.264/HEVC) or Animated GIF.
struct RecordingExportSheetView: View {
    static let sheetWidth = 460.0
    private static let optionControlWidth = 292.0

    @Bindable var model: RecordingEditorModel
    var pendingSwitchTitle: String? = nil
    var onConfirmPendingSwitch: () -> Void = {}
    var onCancelPendingSwitch: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    @State private var codecDraft: RecordingExportCodec = .h264
    @State private var resolutionDraft: RecordingExportResolution = .source
    @State private var gifWidthDraft = RecordingGIFExportConfig.default.maxWidth
    @State private var gifFPSDraft = RecordingGIFExportConfig.default.frameRate
    @State private var destinationURL: URL?
    @State private var isSyncing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Export Recording", systemImage: "square.and.arrow.up")
                    .font(.headline)
                Spacer()
                if !model.exportPhase.isExporting {
                    Button("Close", systemImage: "xmark") {
                        model.resetExportPhase()
                        dismiss()
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Close")
                }
            }
            .frame(minHeight: 20)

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
        .frame(width: Self.sheetWidth)
        .interactiveDismissDisabled(model.exportPhase.isExporting)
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
        .onChange(of: model.exportFormat) { _, _ in
            refreshDestinationURL()
        }
        .onChange(of: model.masterVideoURL) { _, _ in
            refreshDestinationURL()
        }
        .onChange(of: model.exportPhase) { _, next in
            if case .idle = next {
                refreshDestinationURL()
            }
        }
        .recordingEditorSwitchAlert(
            isActive: pendingSwitchTitle != nil,
            nextRecordingTitle: pendingSwitchTitle,
            onConfirmSwitch: onConfirmPendingSwitch,
            onCancelSwitch: onCancelPendingSwitch
        )
    }

    private var configurationContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            optionRow("Format") {
                RecordingExportSegmentedControl(
                    title: "Format",
                    options: RecordingExportFormat.allCases,
                    selection: $model.exportFormat,
                    label: \.title
                )
            }

            optionsSection

            Divider()

            summaryRows

            if let eventLogError = model.eventLogErrorMessage {
                Label {
                    Text("Cursor and zoom data couldn’t be read (\(eventLogError)).")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .foregroundStyle(.orange)
            } else if model.isEventLogMissing {
                Label {
                    Text("Cursor and zoom data wasn’t found — export will omit cursor redraw and auto-zoom.")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .foregroundStyle(.orange)
            }

            HStack(spacing: 8) {
                Text("Your original recording stays untouched.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                Button {
                    model.startExport()
                } label: {
                    ZStack {
                        Text("Export MP4")
                            .opacity(model.exportFormat == .mp4 ? 1 : 0)
                            .accessibilityHidden(model.exportFormat != .mp4)
                        Text("Export GIF")
                            .opacity(model.exportFormat == .gif ? 1 : 0)
                            .accessibilityHidden(model.exportFormat != .gif)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(model.isExportBlocked)
                .accessibilityLabel("Export \(model.exportFormat.shortTitle)")
            }
        }
    }

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.exportFormat {
            case .mp4:
                mp4Options
            case .gif:
                gifOptions
            }

            // Reserve the GIF notice slot in both formats so toggling MP4 <-> GIF
            // never shifts the Format control or the Cancel/Export row.
            if let notice = activeGIFNotice {
                Label {
                    Text(verbatim: notice.message)
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: notice.systemImage)
                }
                .foregroundStyle(notice.tint)
                .opacity(model.exportFormat == .gif ? 1 : 0)
                .accessibilityHidden(model.exportFormat != .gif)
            }
        }
    }

    private var mp4Options: some View {
        Group {
            optionRow("Codec") {
                RecordingExportSegmentedControl(
                    title: "Codec",
                    options: RecordingExportCodec.allCases,
                    selection: $codecDraft,
                    label: \.title
                )
            }

            optionRow("Resolution") {
                RecordingExportSegmentedControl(
                    title: "Resolution",
                    options: RecordingExportResolution.allCases,
                    selection: $resolutionDraft,
                    label: \.title
                )
            }
        }
    }

    private var gifOptions: some View {
        Group {
            optionRow("Max Width") {
                RecordingExportSegmentedControl(
                    title: "Max Width",
                    options: RecordingGIFExportConfig.widthPresets,
                    selection: $gifWidthDraft,
                    label: RecordingExportFormatting.pixelWidth
                )
            }

            optionRow("Frame Rate") {
                RecordingExportSegmentedControl(
                    title: "Frame Rate",
                    options: RecordingGIFExportConfig.frameRatePresets,
                    selection: $gifFPSDraft,
                    label: RecordingExportFormatting.frameRate
                )
            }
        }
    }

    private func optionRow<Control: View>(
        _ title: String,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack {
            Text(title)
                .font(.callout)
            Spacer()
            control()
                .frame(width: Self.optionControlWidth)
        }
    }

    private var activeGIFNotice: (message: String, systemImage: String, tint: Color)? {
        if model.exceedsGIFDurationCap {
            (
                message: RecordingExportFormatting.gifDurationLimitMessage(
                    maxSeconds: model.gifMaxDurationSeconds,
                    fps: model.project.gifConfig.clampedFrameRate
                ),
                systemImage: "exclamationmark.octagon.fill",
                tint: .red
            )
        } else if model.isGIFClipLong {
            (
                message: "Long clips produce large GIFs. Trim under 15 s for best file size.",
                systemImage: "exclamationmark.triangle.fill",
                tint: .orange
            )
        } else {
            nil
        }
    }

    private var resolvedDestinationURL: URL {
        destinationURL ?? model.predictedExportURL(for: model.exportFormat)
    }

    private var summaryRows: some View {
        let outputURL = resolvedDestinationURL
        let folderURL = outputURL.deletingLastPathComponent()
        let folderDisplayPath = SaveFolder.displayPath(for: folderURL)
        let fileName = outputURL.lastPathComponent

        return VStack(alignment: .leading, spacing: 4) {
            summaryRow(
                title: "Output Dimensions",
                value: RecordingExportFormatting.dimensions(for: model.activeExportOutputSize)
            )
            .monospacedDigit()
            summaryRow(
                title: "Duration",
                value: RecordingTransportBarView.formatTimecode(model.trimmedDuration)
            )
            .monospacedDigit()
            summaryRow(
                title: "Estimated Size",
                value: RecordingExportFormatting.estimatedFileSize(
                    bytes: model.estimatedExportBytes,
                    locale: locale
                )
            )
            .monospacedDigit()
            summaryRow(
                title: "File Name",
                value: fileName
            )
            .help(fileName)
            summaryRow(
                title: "Save To",
                value: folderDisplayPath
            )
            .help(folderURL.path(percentEncoded: false))
        }
        .font(.caption)
    }

    private func summaryRow(title: String, value: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .foregroundStyle(.secondary)
                .layoutPriority(1)
            Spacer(minLength: 8)
            Text(verbatim: value)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .accessibilityElement(children: .combine)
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
                .accessibilityLabel("Export progress")

            HStack {
                Text("Saving a new copy with your edits")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel, action: model.cancelExport)
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func completedContent(result: RecordingExportResult, format: RecordingExportFormat) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(format.shortTitle) Export Complete")
                        .font(.callout.weight(.medium))
                    Text(verbatim: result.outputURL.lastPathComponent)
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
                Label {
                    Text(verbatim: warning)
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .foregroundStyle(.orange)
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
                    Text(verbatim: message)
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
            Label {
                Text(verbatim: message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }

            HStack {
                Button("Back") {
                    model.resetExportPhase()
                }
                Spacer()
                Button("Try Again") {
                    model.startExport()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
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
        refreshDestinationURL()
    }

    private func refreshDestinationURL() {
        destinationURL = model.predictedExportURL(for: model.exportFormat)
    }
}
