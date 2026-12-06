import SwiftUI

/// Segmented Area · Window · Screen selector inside the floating recording toolbar.
struct RecordingToolbarModePicker: View {
    let selection: RecordingSourceMode
    let onSelect: (RecordingSourceMode) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        HStack(spacing: 2) {
            ForEach(RecordingSourceMode.allCases, id: \.self) { mode in
                modeButton(for: mode)
            }
        }
        .padding(2)
        .background {
            Capsule()
                .fill(.primary.opacity(0.07))
                .overlay {
                    if colorSchemeContrast == .increased {
                        Capsule()
                            .strokeBorder(.separator, lineWidth: 1)
                    }
                }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recording mode")
    }

    private func modeButton(for mode: RecordingSourceMode) -> some View {
        let isSelected = selection == mode
        return Button {
            onSelect(mode)
        } label: {
            Label(mode.title, systemImage: Self.symbolName(for: mode))
                .labelStyle(.titleAndIcon)
                .font(.callout.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .padding(.horizontal, 9)
                .frame(height: 26)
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
                            .shadow(color: .black.opacity(0.08), radius: 1.5, y: 0.5)
                    }
                }
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help("Record \(mode.title.lowercased())")
    }

    private static func symbolName(for mode: RecordingSourceMode) -> String {
        switch mode {
        case .area: "rectangle.dashed"
        case .window: "macwindow"
        case .screen: "display"
        }
    }
}
