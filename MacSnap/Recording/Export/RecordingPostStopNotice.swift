import SwiftUI

/// Warning line inside the post-stop card: one-line title plus an optional one-line detail so long
/// messages never change the card height. The full message stays available via tooltip and VoiceOver.
struct RecordingPostStopNotice: View {
    let title: String
    var detail: String?
    var tooltip: String?

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
        }
        .help(tooltip ?? detail ?? title)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        if let tooltip, tooltip != title, tooltip != detail {
            "\(title). \(tooltip)"
        } else if let detail {
            "\(title). \(detail)"
        } else {
            title
        }
    }
}
