import SwiftUI

/// Bottom-right "recording saved" card: preview, title and meta line, then one row whose content
/// follows the export phase (ready → exporting → done, or an error with a retry).
struct RecordingPostStopView: View {
    @Bindable var model: RecordingPostStopModel
    /// Off only for static renders (screenshots), where AppKit tracking views can't be drawn.
    var tracksPointer = true

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State private var isHovering: Bool
    @State private var isShowingExportOptions = false

    static let cardWidth = 340.0

    init(model: RecordingPostStopModel, tracksPointer: Bool = true, isHovering: Bool = false) {
        self.model = model
        self.tracksPointer = tracksPointer
        _isHovering = State(initialValue: isHovering)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RecordingPostStopPreview(
                model: model,
                showsCloseButton: isHovering || voiceOverEnabled,
                tracksPointer: tracksPointer
            )
                .padding(6)

            VStack(alignment: .leading, spacing: 12) {
                header
                phaseContent
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 12)
        }
        .frame(width: Self.cardWidth)
        // Ideal height is the minimum, so the panel grows to show the whole preview instead of
        // letting the aspect-fit preview collapse (it was clipped to a sliver at the top).
        .fixedSize(horizontal: false, vertical: true)
        .background {
            if tracksPointer {
                RecordingPostStopHoverTracker { location in
                    isHovering = location != nil
                }
            }
        }
        .modifier(RecordingPostStopCardBackground())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recording saved")
        .task {
            model.prepareMetadata()
            model.loadThumbnail()
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.recordingTitle)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.masterVideoURL.lastPathComponent)
                Text(model.metaText)
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            moreMenu
        }
    }

    private var moreMenu: some View {
        Menu {
            Button("Keep Original", systemImage: "checkmark.circle", action: model.keepOriginal)
            Button("Show in Finder", systemImage: "folder", action: model.revealOriginal)
            Button("Copy", systemImage: "doc.on.doc", action: model.copyOriginal)
            Divider()
            Button("Move to Trash", systemImage: "trash", role: .destructive, action: model.moveOriginalToTrash)
        } label: {
            Label("More", systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
                .font(.system(size: 15))
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(.secondary)
        .help("More")
        .accessibilityLabel("More actions")
    }

    @ViewBuilder
    private var phaseContent: some View {
        switch model.phase {
        case .ready:
            VStack(alignment: .leading, spacing: 10) {
                if let warning = model.eventLogWarning {
                    RecordingPostStopNotice(title: warning)
                }
                HStack(spacing: 8) {
                    exportOptionsButton
                    Spacer(minLength: 4)
                    Button("Edit", action: model.openInEditor)
                        .help("Open in the editor to trim and adjust zoom")
                    Button("Export") {
                        model.startExport()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .help(model.eventLogWarning == nil ? "Export with auto-zoom" : "Export without cursor or auto-zoom")
                }
            }

        case let .exporting(progress):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Exporting…")
                    Spacer()
                    Text(progress, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
                HStack(spacing: 10) {
                    ProgressView(value: progress, total: 1.0)
                        .accessibilityLabel("Export progress")
                    Button("Cancel", action: model.cancelExport)
                        .keyboardShortcut(.cancelAction)
                }
            }

        case let .completed(result):
            VStack(alignment: .leading, spacing: 10) {
                Label {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Exported")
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
                    RecordingPostStopNotice(title: warning)
                }
                HStack(spacing: 8) {
                    Button("Show in Finder", action: model.revealExported)
                    Button("Copy", action: model.copyExported)
                    Spacer(minLength: 4)
                    Button("Open", action: model.openExported)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }

        case let .eventLogError(message):
            VStack(alignment: .leading, spacing: 10) {
                RecordingPostStopNotice(
                    title: message,
                    detail: "Export without them to get the video without cursor and auto-zoom."
                )
                HStack {
                    Spacer()
                    Button("Export Without Them") {
                        model.startExport(allowWithoutEventLog: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }

        case let .failed(message):
            VStack(alignment: .leading, spacing: 10) {
                RecordingPostStopNotice(title: message)
                HStack {
                    exportOptionsButton
                    Spacer()
                    Button("Retry") {
                        model.startExport()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    private var exportOptionsButton: some View {
        Button {
            isShowingExportOptions = true
        } label: {
            Label(model.exportSummaryText, systemImage: "gearshape")
                .lineLimit(1)
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .foregroundStyle(.secondary)
        .help("Export options")
        .accessibilityLabel("Export options, \(model.exportSummaryText)")
        .popover(isPresented: $isShowingExportOptions, arrowEdge: .bottom) {
            RecordingPostStopExportOptions(model: model)
        }
    }
}
