import SwiftUI

/// Compact 3-bar live microphone level indicator displayed next to the microphone toggle.
struct RecordingMicLevelBarsView: View {
    let level: Double

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let barThresholds = [0.12, 0.42, 0.72]
    private static let barHeights = [5.0, 9.0, 12.0]

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<Self.barThresholds.count, id: \.self) { index in
                let threshold = Self.barThresholds[index]
                let maxHeight = Self.barHeights[index]
                let fillFraction = min(max((level - threshold * 0.5) / (1.0 - threshold * 0.5), 0.0), 1.0)
                let activeHeight = max(3.0, maxHeight * fillFraction)
                let isLit = level >= threshold

                Capsule()
                    .fill(isLit ? Color.green : Color.primary.opacity(0.22))
                    .frame(width: 2.5, height: isLit ? activeHeight : 3.0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: level)
            }
        }
        .frame(height: 12, alignment: .bottom)
        .accessibilityHidden(true)
    }
}
