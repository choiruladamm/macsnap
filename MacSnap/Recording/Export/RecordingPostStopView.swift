import SwiftUI

/// Bottom-right "recording saved" card: fixed-height preview, readable title and meta line, then a
/// fixed-height status and action footer so the card never jumps between export phases.
struct RecordingPostStopView: View {
    @Bindable var model: RecordingPostStopModel
    /// Off only for static renders (screenshots), where AppKit tracking views can't be drawn.
    var tracksPointer = true
    /// Off only for static renders so offscreen snapshots don't spawn media tasks.
    var loadsMediaOnAppear = true

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State private var isHovering: Bool

    static let cardWidth = 360.0

    init(
        model: RecordingPostStopModel,
        tracksPointer: Bool = true,
        isHovering: Bool = false,
        loadsMediaOnAppear: Bool = true
    ) {
        self.model = model
        self.tracksPointer = tracksPointer
        self.loadsMediaOnAppear = loadsMediaOnAppear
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

            VStack(alignment: .leading, spacing: 10) {
                header
                RecordingPostStopPhaseFooter(model: model)
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 12)
        }
        .frame(width: Self.cardWidth)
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
            guard loadsMediaOnAppear else { return }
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
                    .truncationMode(.tail)
                    .help(model.masterVideoURL.lastPathComponent)
                Text(model.metaText)
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
            moreMenu
        }
    }

    private var moreMenu: some View {
        Menu {
            if model.phase.isExporting {
                Button("Open in Editor", systemImage: "slider.horizontal.3", action: model.openInEditor)
            }
            Button("Keep Original", systemImage: "checkmark.circle", action: model.keepOriginal)
            Button("Show in Finder", systemImage: "folder", action: model.revealOriginal)
            Button("Copy", systemImage: "doc.on.doc", action: model.copyOriginal)
            Divider()
            Button("Move to Trash", systemImage: "trash", role: .destructive, action: model.moveOriginalToTrash)
        } label: {
            Label("More", systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
                .font(.body)
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(.secondary)
        .help("More actions")
        .accessibilityLabel("More actions")
    }
}
