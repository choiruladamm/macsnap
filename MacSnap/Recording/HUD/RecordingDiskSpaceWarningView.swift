import SwiftUI

/// Compact capsule warning shown in the recording toolbar and HUD when the save volume has low free space.
struct RecordingDiskSpaceWarningView: View {
    let status: RecordingDiskSpaceStatus

    private var iconColor: Color {
        if case .critical = status {
            .red
        } else {
            .orange
        }
    }

    private var detailText: String? {
        status.formattedAvailableSpace.map { "\($0) free" }
    }

    private var accessibilityText: String {
        if let formatted = status.formattedAvailableSpace {
            "Warning: Low disk space, \(formatted) available"
        } else {
            "Warning: Low disk space"
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(iconColor)
                .accessibilityHidden(true)

            Text("Low disk space")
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
