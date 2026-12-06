import SwiftUI

/// Pure visual overlay drawn strictly outside a recorded area rectangle.
///
/// Renders a bright system-red outer glow for the first 3 seconds of recording, then dims to an
/// unobtrusive hairline. All strokes and shadows are masked strictly outside `cutoutRect` so no
/// pixels ever bleed inside the recorded region.
struct RecordingAreaBorderView: View {
    let cutoutRect: CGRect
    let isDimmed: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var isIncreasedContrast: Bool {
        colorSchemeContrast == .increased
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            brightBorder
                .opacity(isDimmed ? 0 : 1)

            dimmedHairline
                .opacity(isDimmed ? 1 : 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .compositingGroup()
        .mask {
            OuterCutoutMask(cutoutRect: cutoutRect)
                .fill(style: FillStyle(eoFill: true))
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.45), value: isDimmed)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var brightBorder: some View {
        let lineWidth = isIncreasedContrast ? 2.5 : 2.0
        let strokeRect = cutoutRect.insetBy(dx: -lineWidth * 0.5, dy: -lineWidth * 0.5)
        return Rectangle()
            .stroke(Color.red.opacity(isIncreasedContrast ? 1.0 : 0.92), lineWidth: lineWidth)
            .frame(width: strokeRect.width, height: strokeRect.height)
            .offset(x: strokeRect.minX, y: strokeRect.minY)
            .shadow(color: Color.red.opacity(isIncreasedContrast ? 0.65 : 0.5), radius: 7)
            .shadow(color: Color.red.opacity(isIncreasedContrast ? 0.45 : 0.3), radius: 2.5)
    }

    private var dimmedHairline: some View {
        let lineWidth = isIncreasedContrast ? 1.5 : 1.0
        let strokeRect = cutoutRect.insetBy(dx: -lineWidth * 0.5, dy: -lineWidth * 0.5)
        return Rectangle()
            .stroke(Color.red.opacity(isIncreasedContrast ? 0.85 : 0.45), lineWidth: lineWidth)
            .frame(width: strokeRect.width, height: strokeRect.height)
            .offset(x: strokeRect.minX, y: strokeRect.minY)
            .shadow(color: Color.red.opacity(isIncreasedContrast ? 0.35 : 0.14), radius: isIncreasedContrast ? 2 : 1)
    }
}

/// Even-odd shape covering the full view bounds while punching out `cutoutRect`.
private nonisolated struct OuterCutoutMask: Shape {
    let cutoutRect: CGRect

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(rect)
        path.addRect(cutoutRect)
        return path
    }
}
