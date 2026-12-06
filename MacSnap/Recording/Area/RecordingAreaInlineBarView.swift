import SwiftUI

/// Inline control bar anchored next to the adjustable recording area selection.
///
/// Includes aspect-ratio presets, an editable pixel-size text field, optional "Use Last Area",
/// Cancel, and a prominent Record button.
struct RecordingAreaInlineBarView: View {
    struct Actions {
        var onSelectAspect: (RecordingAreaAspectPreset) -> Void = { _ in }
        var onCommitSize: (String) -> Void = { _ in }
        var onUseLastArea: () -> Void = {}
        var onCancel: () -> Void = {}
        var onRecord: () -> Void = {}
    }

    @Bindable var model: RecordingAreaOverlayModel
    var actions = Actions()

    @FocusState private var isSizeFieldFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        HStack(spacing: 5) {
            aspectPresetsGroup

            Divider()
                .frame(height: 18)
                .padding(.horizontal, 2)

            sizeField

            if model.hasLastArea {
                Button("Use Last Area", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90", action: actions.onUseLastArea)
                    .buttonStyle(RecordingToolbarToggleButtonStyle())
                    .help("Restore the last recording area on this display")
            }

            Divider()
                .frame(height: 18)
                .padding(.horizontal, 2)

            Button("Cancel", action: actions.onCancel)
                .buttonStyle(RecordingToolbarToggleButtonStyle())
                .help("Cancel selection (Esc)")

            Button(action: actions.onRecord) {
                HStack(spacing: 5) {
                    Image(systemName: "record.circle.fill")
                        .font(.system(size: 12, weight: .bold))
                    Text("Record")
                }
            }
            .buttonStyle(RecordingPrimaryActionButtonStyle())
            .help("Start recording selected area (Return)")
            .accessibilityLabel("Start recording")
            .padding(.trailing, 5)
        }
        .padding(.leading, 6)
        .frame(height: 40)
        .fixedSize()
        .modifier(RecordingHUDBackground())
        .onChange(of: isSizeFieldFocused) { _, focused in
            model.isEditingSize = focused
            if !focused {
                actions.onCommitSize(model.sizeText)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recording area controls")
    }

    private var aspectPresetsGroup: some View {
        HStack(spacing: 1) {
            ForEach(RecordingAreaAspectPreset.allCases) { preset in
                let isSelected = model.aspectPreset == preset
                Button {
                    isSizeFieldFocused = false
                    actions.onSelectAspect(preset)
                } label: {
                    Text(preset.title)
                        .font(.caption.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .padding(.horizontal, 7)
                        .frame(height: 24)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(colorScheme == .dark ? Color.white.opacity(0.16) : Color(nsColor: .controlBackgroundColor).opacity(0.92))
                                    .overlay {
                                        Capsule()
                                            .strokeBorder(
                                                .separator,
                                                lineWidth: colorSchemeContrast == .increased ? 1.25 : 0.5
                                            )
                                    }
                            }
                        }
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Aspect ratio \(preset.title)")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .help("Lock aspect ratio: \(preset.title)")
            }
        }
        .padding(2)
        .background {
            Capsule()
                .fill(.primary.opacity(0.07))
        }
    }

    private var sizeField: some View {
        TextField("Width × Height", text: $model.sizeText)
            .textFieldStyle(.plain)
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .multilineTextAlignment(.center)
            .focused($isSizeFieldFocused)
            .onSubmit {
                actions.onCommitSize(model.sizeText)
                isSizeFieldFocused = false
            }
            .padding(.horizontal, 8)
            .frame(width: 102, height: 26)
            .background {
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.65))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(
                                isSizeFieldFocused ? Color.accentColor : Color.secondary.opacity(0.35),
                                lineWidth: isSizeFieldFocused ? 1.5 : (colorSchemeContrast == .increased ? 1.25 : 0.75)
                            )
                    }
            }
            .help("Selection size in pixels (e.g. 1920 × 1080)")
            .accessibilityLabel("Selection size in pixels")
    }
}
