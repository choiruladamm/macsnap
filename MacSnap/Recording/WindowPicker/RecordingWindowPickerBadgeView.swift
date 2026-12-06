import SwiftUI

/// Floating app icon + window title badge shown over the hovered/selected window in the window picker.
struct RecordingWindowPickerBadgeView: View {
    let appName: String
    let windowTitle: String?
    let appIcon: NSImage?

    @Environment(\.recordingSurfaceUsesMaterial) private var usesMaterial
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var cleanedTitle: String? {
        let trimmed = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty || trimmed == appName {
            return nil
        }
        return trimmed
    }

    private var primaryTitle: String {
        if !appName.isEmpty {
            appName
        } else if let cleanedTitle {
            cleanedTitle
        } else {
            "Window"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            iconView

            VStack(alignment: .leading, spacing: 1) {
                Text(primaryTitle)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if !appName.isEmpty, let cleanedTitle {
                    Text(cleanedTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: 280, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background {
            if #available(macOS 26, *), !usesMaterial {
                RoundedRectangle(cornerRadius: 14)
                    .fill(.clear)
                    .glassEffect(.regular, in: .rect(cornerRadius: 14))
                    .overlay {
                        if colorSchemeContrast == .increased {
                            RoundedRectangle(cornerRadius: 14)
                                .strokeBorder(.separator, lineWidth: 1.5)
                        }
                    }
            } else {
                RoundedRectangle(cornerRadius: 14)
                    .fill(.regularMaterial)
                    .overlay {
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(.separator, lineWidth: colorSchemeContrast == .increased ? 1.5 : 0.75)
                    }
            }
        }
        .shadow(color: .black.opacity(0.24), radius: 12, y: 4)
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabelText)
    }

    @ViewBuilder
    private var iconView: some View {
        if let appIcon {
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "macwindow")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 28, height: 28)
                .background(.primary.opacity(0.1), in: .rect(cornerRadius: 7))
                .accessibilityHidden(true)
        }
    }

    private var accessibilityLabelText: String {
        if !appName.isEmpty, let cleanedTitle {
            "\(appName), \(cleanedTitle)"
        } else {
            primaryTitle
        }
    }
}
