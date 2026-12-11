import SwiftUI

/// Fixed-height status and action footer for `RecordingPostStopView`.
/// Keeps the card height and button bar position identical across every export phase so controls
/// never jump under the pointer and `Cancel` never appears where `Export` was.
struct RecordingPostStopPhaseFooter: View {
    @Bindable var model: RecordingPostStopModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var statusSlotHeight = 40.0
    @ScaledMetric(relativeTo: .body) private var actionBarHeight = 28.0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            statusSlot
                .frame(maxWidth: .infinity, minHeight: statusSlotHeight, maxHeight: statusSlotHeight, alignment: .leading)

            actionBar
                .frame(maxWidth: .infinity, minHeight: actionBarHeight, maxHeight: actionBarHeight)
        }
        // Both slots have fixed heights, so a phase change crossfades in place and never resizes the card.
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.phase.kind)
    }

    @ViewBuilder
    private var statusSlot: some View {
        switch model.phase {
        case .ready:
            HStack(spacing: 8) {
                if let warning = model.eventLogWarning {
                    RecordingPostStopNotice(
                        title: "No cursor or zoom data",
                        detail: "Export omits cursor and auto-zoom.",
                        tooltip: warning
                    )
                } else {
                    Label {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Ready to export")
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            Text(model.exportSummaryText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    } icon: {
                        Image(systemName: "checkmark.circle")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                Spacer(minLength: 4)
                exportOptionsButton
            }

        case let .exporting(progress):
            if let pendingAction = model.pendingAction {
                RecordingPostStopNotice(
                    title: confirmationTitle(for: pendingAction, progress: progress),
                    detail: pendingAction.promptDetail
                )
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Exporting…")
                        Spacer()
                        Text(progress, format: .percent.precision(.fractionLength(0)))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    ProgressView(value: progress, total: 1.0)
                        .accessibilityLabel("Export progress")
                }
            }

        case let .completed(result):
            if let warning = result.warning {
                RecordingPostStopNotice(
                    title: "Exported without cursor or zoom",
                    detail: warning,
                    tooltip: warning
                )
            } else {
                Label {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Exported")
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Text(result.outputURL.lastPathComponent)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(result.outputURL.lastPathComponent)
                    }
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                }
            }

        case let .eventLogError(message):
            RecordingPostStopNotice(
                title: "Cursor & zoom data unreadable",
                detail: "Export without them, or open in Editor.",
                tooltip: message
            )

        case let .failed(message):
            HStack(spacing: 8) {
                RecordingPostStopNotice(
                    title: "Export failed",
                    detail: message,
                    tooltip: message
                )
                Spacer(minLength: 4)
                exportOptionsButton
            }
        }
    }

    @ViewBuilder
    private var actionBar: some View {
        switch model.phase {
        case .ready:
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Edit", action: model.openInEditor)
                    .help("Open in the editor to trim and adjust zoom")
                Button("Export", action: startExport)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .help(model.eventLogWarning == nil ? "Export with auto-zoom" : "Export without cursor or auto-zoom")
            }

        case .exporting:
            if let pendingAction = model.pendingAction {
                HStack(spacing: 8) {
                    Button(role: .destructive, action: model.confirmPendingAction) {
                        Text(pendingAction.confirmButtonTitle)
                            .foregroundStyle(.red)
                    }
                    Spacer(minLength: 4)
                    if pendingAction.supportsBackgroundCompletion {
                        Button(pendingAction.cancelButtonTitle, action: model.cancelPendingAction)
                        Button("Background", action: model.continueExportInBackground)
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                            .help("Close card and let export finish in the background")
                    } else {
                        Button(pendingAction.cancelButtonTitle, action: model.cancelPendingAction)
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                    }
                }
            } else {
                // Placed at the leading edge so Cancel never lands where Export was on the trailing edge.
                HStack(spacing: 8) {
                    Button("Cancel", action: model.requestCancelExport)
                        .help("Stop the running export")
                    Spacer(minLength: 0)
                }
            }

        case .completed:
            HStack(spacing: 8) {
                Button("Show in Finder", action: model.revealExported)
                Button("Copy", action: model.copyExported)
                Spacer(minLength: 4)
                Button("Edit", action: model.openInEditor)
                    .help("Open in the editor to trim and adjust zoom")
                Button("Open", action: model.openExported)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }

        case .eventLogError:
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Edit", action: model.openInEditor)
                    .help("Open in the editor to trim and adjust zoom")
                Button("Export Without Them", action: exportWithoutEventLog)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }

        case .failed:
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Edit", action: model.openInEditor)
                    .help("Open in the editor to trim and adjust zoom")
                Button("Retry", action: startExport)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var exportOptionsButton: some View {
        Button("Options", systemImage: "gearshape", action: toggleExportOptions)
            .controlSize(.small)
            .help("Export options (\(model.exportSummaryText))")
            .accessibilityLabel("Export options, \(model.exportSummaryText)")
            .popover(isPresented: $model.isShowingExportOptions, arrowEdge: .bottom) {
                RecordingPostStopExportOptions(model: model)
            }
    }

    private func toggleExportOptions() {
        guard !model.isClosing else { return }
        model.isShowingExportOptions.toggle()
    }

    private func startExport() {
        model.startExport()
    }

    private func exportWithoutEventLog() {
        model.startExport(allowWithoutEventLog: true)
    }

    private func confirmationTitle(for action: RecordingPostStopPendingAction, progress: Double) -> String {
        switch action {
        case .dismiss, .cancelExport:
            let formattedPercent = progress.formatted(.percent.precision(.fractionLength(0)))
            return "\(action.promptTitle) (\(formattedPercent))"
        case .keepOriginal, .openInEditor, .moveToTrash:
            return action.promptTitle
        }
    }
}
