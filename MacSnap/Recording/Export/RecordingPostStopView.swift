import SwiftUI

/// Compact post-recording panel offering "Export with Auto-Zoom" or "Keep Original" with live progress.
struct RecordingPostStopView: View {
    @Bindable var model: RecordingPostStopModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                if let thumbnail = model.thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 76, height: 48)
                        .clipShape(.rect(cornerRadius: 8))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(.separator, lineWidth: 1)
                        }
                } else {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(.quaternary)
                        .frame(width: 76, height: 48)
                        .overlay {
                            Image(systemName: "video.fill")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                        }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("Recording Saved")
                        .font(.headline)

                    Text(model.recordingTitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 6) {
                        Text(model.formattedDuration)
                            .monospacedDigit()
                        Text("·")
                        Text(model.zoomSummaryText)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                Button("Close", systemImage: "xmark", action: model.dismiss)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Close panel")
            }

            Divider()

            switch model.phase {
            case .ready:
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Picker("Format", selection: $model.codec) {
                            ForEach(RecordingExportCodec.allCases) { codec in
                                Text(codec.title).tag(codec)
                            }
                        }
                        .pickerStyle(.segmented)

                        Picker("Resolution", selection: $model.resolution) {
                            ForEach(RecordingExportResolution.allCases) { res in
                                Text(res.title).tag(res)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    .controlSize(.small)

                    Toggle("Add background frame & shadow", isOn: $model.frameStyleEnabled)
                        .controlSize(.small)

                    HStack(spacing: 8) {
                        Button("Keep Original", action: model.keepOriginal)
                            .keyboardShortcut(.cancelAction)

                        Button("Edit…", systemImage: "slider.horizontal.3", action: model.openInEditor)

                        Spacer()

                        Button(action: model.startExport) {
                            Label("Export", systemImage: "sparkles")
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .help("Export with Auto-Zoom")
                    }
                }

            case let .exporting(progress):
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Exporting with Auto-Zoom…")
                            .font(.callout)
                        Spacer()
                        Text(progress, format: .percent.precision(.fractionLength(0)))
                            .font(.callout)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    ProgressView(value: progress, total: 1.0)

                    HStack {
                        Text("Original recording is never modified")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel", role: .cancel, action: model.cancelExport)
                    }
                }

            case let .completed(result):
                VStack(alignment: .leading, spacing: 10) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Auto-Zoom Export Complete")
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

                    HStack(spacing: 8) {
                        Button("Reveal in Finder", systemImage: "folder", action: model.revealExported)
                        Button("Open", systemImage: "play.fill", action: model.openExported)
                        Spacer()
                        Button("Done", action: model.dismiss)
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                    }
                }

            case let .failed(message):
                VStack(alignment: .leading, spacing: 10) {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button("Keep Original", action: model.keepOriginal)
                        Spacer()
                        Button("Try Again", action: model.startExport)
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 410)
        .background(.ultraThinMaterial, in: .rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(.separator, lineWidth: 1)
        }
        .task {
            model.loadThumbnail()
        }
    }
}
