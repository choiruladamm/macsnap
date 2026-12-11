import SwiftUI

/// Native countdown plate: refined circular material disc with a thin precision progress ring
/// and crisp numeral, paired with a hint pill to start immediately or cancel.
struct RecordingCountdownView: View {
    let remaining: Int
    let total: Int
    let ringProgress: Double
    /// Return and Esc only reach the countdown while its panel is key; the copy drops them otherwise.
    var isKeyboardFocused = true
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

    /// The disc is 148 pt; the progress ring hugs its edge (5 pt inset) so it reads as the disc's outline.
    nonisolated static let discDiameter = 148.0
    nonisolated static let ringDiameter = 138.0

    nonisolated static func accessibilityLabel(for remaining: Int) -> String {
        let clamped = max(0, remaining)
        let unit = clamped == 1 ? "second" : "seconds"
        return "Recording starts in \(clamped) \(unit)"
    }

    nonisolated static func hintText(isKeyboardFocused: Bool) -> String {
        isKeyboardFocused ? "Click or press Return to start now · Esc to cancel" : "Click to start now"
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
                        .frame(width: Self.ringDiameter, height: Self.ringDiameter)

                    Circle()
                        .trim(from: 0, to: displayedProgress)
                        .stroke(
                            Color.red,
                            style: StrokeStyle(lineWidth: 3.5, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                        .frame(width: Self.ringDiameter, height: Self.ringDiameter)

                    Text(remaining, format: .number)
                        .font(.system(size: 56, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .contentTransition(reduceMotion ? .identity : .numericText(countsDown: true))
                }
                .frame(width: Self.discDiameter, height: Self.discDiameter)
                .background {
                    plateBackground
                }
                .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .help(isKeyboardFocused ? "Click or press Return to start recording now" : "Click to start recording now")
            .accessibilityLabel(Self.accessibilityLabel(for: remaining))
            .accessibilityHint(
                isKeyboardFocused
                    ? "Click or press Return to start immediately, or press Escape to cancel"
                    : "Click to start immediately"
            )

            // Sits over whatever is being recorded, so it gets a thick material and primary text
            // instead of glass + secondary, which washed out over light and busy content.
            Text(Self.hintText(isKeyboardFocused: isKeyboardFocused))
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .frame(height: 30)
                .fixedSize()
                .background(.thickMaterial, in: .capsule)
                .overlay {
                    Capsule()
                        .strokeBorder(.separator, lineWidth: colorSchemeContrast == .increased ? 1.5 : 0.5)
                }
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
