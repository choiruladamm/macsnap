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

    /// Calculates a screen-edge docked origin vertically centered inside `visibleFrame`.
    func panelOrigin(
        for size: CGSize,
        in visibleFrame: CGRect,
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

        let rawY = Double(visibleFrame.midY) - Double(size.height) / 2.0
        let maxY = max(Double(visibleFrame.minY), Double(visibleFrame.maxY) - Double(size.height))
        let clampedY = min(max(rawY, Double(visibleFrame.minY)), maxY)

        return CGPoint(x: clampedX.rounded(), y: clampedY.rounded())
    }
}
