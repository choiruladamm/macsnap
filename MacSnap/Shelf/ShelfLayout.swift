import Foundation

/// Shared layout constants for the floating drag-and-drop shelf panel and its views.
nonisolated enum ShelfLayout {
    static let panelWidth = 276.0
    static let emptyPanelHeight = 256.0
    static let maxPanelHeight = 520.0
    static let screenEdgeInset = 12.0
    static let panelCornerRadius = 16.0

    static let headerHeight = 42.0
    static let footerHeight = 48.0
    static let contentPadding = 10.0
    static let headerHorizontalPadding = 12.0
    static let itemSpacing = 8.0
    static let rowEstimatedHeight = 58.0

    static let itemCornerRadius = 10.0
    static let thumbnailSize = 40.0
    static let thumbnailCornerRadius = 7.0

    static let dragDistanceThreshold = 3.0
    static let maxStackPreviewItems = 4
    static let stackPreviewOffset = 5.0

    static let edgeStorageKey = "shelfDockedEdge"
    static let verticalPositionStorageKey = "shelfVerticalPosition"

    /// Computes the target panel height for `itemCount`, bounded between empty and maximum heights.
    static func panelHeight(forItemCount itemCount: Int, maxHeight: Double = maxPanelHeight) -> Double {
        let clampedMax = max(emptyPanelHeight, maxHeight)
        guard itemCount > 0 else { return emptyPanelHeight }
        let listHeight = Double(itemCount) * rowEstimatedHeight
            + Double(max(0, itemCount - 1)) * itemSpacing
            + contentPadding * 2
        let total = headerHeight + listHeight + footerHeight + 2.0
        return min(max(total, emptyPanelHeight), clampedMax)
    }
}
