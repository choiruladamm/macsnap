import SwiftUI

/// Export options popover from the card's gear button. Starts from the recording's saved edits,
/// or Settings → Recording defaults when it has none, and only changes this export.
struct RecordingPostStopExportOptions: View {
    @Bindable var model: RecordingPostStopModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    Text("Format")
                        .gridColumnAlignment(.trailing)
                    Picker("Format", selection: $model.codec) {
                        ForEach(RecordingExportCodec.allCases) { codec in
                            Text(codec.title).tag(codec)
                        }
                    }
                    .labelsHidden()
                }
                GridRow {
                    Text("Resolution")
                    Picker("Resolution", selection: $model.resolution) {
                        ForEach(RecordingExportResolution.allCases) { resolution in
                            Text(resolution.title).tag(resolution)
                        }
                    }
                    .labelsHidden()
                }
                GridRow {
                    Text("Zoom")
                    Picker("Zoom", selection: $model.zoomStyle) {
                        ForEach(ZoomStyle.allCases) { style in
                            Text(style.title).tag(style)
                        }
                    }
                    .labelsHidden()
                }
                GridRow {
                    Color.clear
                        .gridCellUnsizedAxes([.horizontal, .vertical])
                    Toggle("Background frame & shadow", isOn: $model.frameStyleEnabled)
                        .fixedSize()
                }
            }
            .pickerStyle(.segmented)

            Text(model.exportOptionsFootnote)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .fixedSize()
        .onExitCommand {
            model.isShowingExportOptions = false
        }
    }
}
