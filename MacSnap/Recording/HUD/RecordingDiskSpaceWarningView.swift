import SwiftUI

/// Compact capsule warning shown in the recording toolbar and HUD when the save volume has low free space.
struct RecordingDiskSpaceWarningView: View {
    let status: RecordingDiskSpaceStatus

    private var isCritical: Bool {
        if case .critical = status { true } else { false }
    }

    private var iconColor: Color {
        isCritical ? .red : .orange
    }

    private var titleText: String {
        isCritical ? "Not enough disk space" : "Low disk space"
    }

    private var detailText: String? {
        status.formattedAvailableSpace.map { "\($0) free" }
    }

    private var accessibilityText: String {
        if let formatted = status.formattedAvailableSpace {
            "Warning: \(titleText), \(formatted) available"
        } else {
            "Warning: \(titleText)"
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(iconColor)
                .accessibilityHidden(true)

            Text(titleText)
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)

            if let detailText {
                Text("·")
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)

                Text(detailText)
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 11)
        .frame(height: 28)
        .fixedSize()
        .modifier(RecordingHUDBackground())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }
}
