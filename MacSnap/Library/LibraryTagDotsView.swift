import SwiftUI

/// Compact row of Finder tag dots displayed alongside capture metadata in Grid and List views.
struct LibraryTagDotsView: View {
    let tags: [String]
    let maxVisible = 3

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        if !tags.isEmpty {
            HStack(spacing: 3) {
                if differentiateWithoutColor {
                    Image(systemName: "tag.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(tags.prefix(maxVisible)), id: \.self) { tag in
                        Circle()
                            .fill(FinderTag.color(for: tag) ?? .secondary)
                            .frame(width: 7, height: 7)
                    }
                }
            }
            .help(tags.formatted())
            .accessibilityHidden(true)
        }
    }
}
