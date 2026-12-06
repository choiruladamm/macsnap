import Foundation

/// Screen edge where the floating shelf panel docks.
nonisolated enum ShelfEdge: String, CaseIterable, Sendable {
    case leading
    case trailing

    var opposite: ShelfEdge {
        switch self {
        case .leading: .trailing
        case .trailing: .leading
        }
    }

    var toggleLabel: String {
        switch self {
        case .leading: "Move Shelf to Right Edge"
        case .trailing: "Move Shelf to Left Edge"
        }
    }

    var toggleSymbolName: String {
        switch self {
        case .leading: "sidebar.right"
        case .trailing: "sidebar.left"
        }
    }

    /// Calculates a screen-edge docked origin; `centerYFraction` places the panel's centre
    /// along the height of `visibleFrame` (0 = bottom, 0.5 = middle, 1 = top), clamped on screen.
    func panelOrigin(
        for size: CGSize,
        in visibleFrame: CGRect,
        centerYFraction: Double = 0.5,
        inset: Double = ShelfLayout.screenEdgeInset
    ) -> CGPoint {
        let rawX: Double = switch self {
        case .leading:
            Double(visibleFrame.minX) + inset
        case .trailing:
            Double(visibleFrame.maxX) - Double(size.width) - inset
        }
        let maxX = max(Double(visibleFrame.minX), Double(visibleFrame.maxX) - Double(size.width))
        let clampedX = min(max(rawX, Double(visibleFrame.minX)), maxX)

        let rawY = Double(visibleFrame.minY) + Double(visibleFrame.height) * centerYFraction - Double(size.height) / 2.0
        let maxY = max(Double(visibleFrame.minY), Double(visibleFrame.maxY) - Double(size.height))
        let clampedY = min(max(rawY, Double(visibleFrame.minY)), maxY)

        return CGPoint(x: clampedX.rounded(), y: clampedY.rounded())
    }

    /// Edge nearest to a panel whose centre is at `midX`.
    static func nearest(toMidX midX: Double, in visibleFrame: CGRect) -> ShelfEdge {
        midX < Double(visibleFrame.midX) ? .leading : .trailing
    }
}
