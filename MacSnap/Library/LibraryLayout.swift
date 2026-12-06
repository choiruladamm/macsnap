import Foundation

/// Shared layout constants for the Library window.
enum LibraryLayout {
    static let defaultWindowWidth = 960.0
    static let defaultWindowHeight = 640.0
    static let minWindowWidth = 680.0
    static let minWindowHeight = 420.0

    static let sidebarMinWidth = 175.0
    static let sidebarIdealWidth = 210.0
    static let sidebarMaxWidth = 250.0

    static let minThumbnailSize = 140.0
    static let defaultThumbnailSize = 210.0
    static let maxThumbnailSize = 340.0

    static let thumbnailCornerRadius = 9.0
    static let selectionRingPadding = 3.0
    static let selectionRingLineWidth = 2.5
    static let thumbnailAspectRatio = 16.0 / 10.0

    nonisolated static let gridSpacing = 18.0
    static let gridPadding = 20.0
    static let sectionSpacing = 24.0

    static let thumbnailSizeStorageKey = "libraryThumbnailSize"
    static let layoutModeStorageKey = "libraryLayoutMode"
    static let sortOrderStorageKey = "librarySortOrder"

    nonisolated static func columnCount(forWidth width: Double, minColumnWidth: Double) -> Int {
        guard width > 0 else { return 1 }
        return max(1, Int((width + gridSpacing) / (minColumnWidth + gridSpacing)))
    }
}
