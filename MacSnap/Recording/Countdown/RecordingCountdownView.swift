import SwiftUI

/// Native countdown plate: refined circular material disc with a thin precision progress ring
/// and crisp numeral, paired with a hint pill to start immediately or cancel.
struct RecordingCountdownView: View {
    let remaining: Int
    let total: Int
    let ringProgress: Double
    var onStartNow: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.recordingSurfaceUsesMaterial) private var usesMaterial
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var displayedProgress: Double {
        if reduceMotion {
            Double(max(0, remaining)) / Double(max(1, total))
        } else {
            min(max(ringProgress, 0.0), 1.0)
        }
    }

    nonisolated static func accessibilityLabel(for remaining: Int) -> String {
        let clamped = max(0, remaining)
        let unit = clamped == 1 ? "second" : "seconds"
        return "Recording starts in \(clamped) \(unit)"
    }

    var body: some View {
        VStack(spacing: 14) {
            Button(action: onStartNow) {
                ZStack {
                    Circle()
                        .stroke(
                            .primary.opacity(colorSchemeContrast == .increased ? 0.22 : 0.1),
                            lineWidth: 3.5
                        )
                        .frame(width: 122, height: 122)

                    Circle()
                        .trim(from: 0, to: displayedProgress)
                        .stroke(
                            Color.red,
                            style: StrokeStyle(lineWidth: 3.5, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                        .frame(width: 122, height: 122)

                    Text(remaining, format: .number)
                        .font(.system(size: 56, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .contentTransition(reduceMotion ? .identity : .numericText(countsDown: true))
                }
                .frame(width: 148, height: 148)
                .background {
                    plateBackground
                }
                .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .help("Click or press Return to start recording now")
            .accessibilityLabel(Self.accessibilityLabel(for: remaining))
            .accessibilityHint("Click or press Return to start immediately, or press Escape to cancel")

            Text("Click or press Return to start now · Esc to cancel")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .fixedSize()
                .modifier(RecordingHUDBackground())
                .accessibilityHidden(true)
        }
        .padding(12)
    }

    @ViewBuilder
    private var plateBackground: some View {
        if #available(macOS 26, *), !usesMaterial {
            Circle()
                .fill(.clear)
                .glassEffect(.regular, in: .circle)
                .overlay {
                    if colorSchemeContrast == .increased {
                        Circle()
                            .strokeBorder(.separator, lineWidth: 1.5)
                    }
                }
        } else {
            Circle()
                .fill(.regularMaterial)
                .overlay {
                    Circle()
                        .strokeBorder(.separator, lineWidth: colorSchemeContrast == .increased ? 1.5 : 0.5)
                }
        }
    }
}
