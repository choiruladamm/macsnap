import SwiftUI

/// Standard macOS Finder tag color presets and semantic color mappings.
enum FinderTag {
    nonisolated static let standardNames = [
        "Red",
        "Orange",
        "Yellow",
        "Green",
        "Blue",
        "Purple",
        "Gray",
    ]

    nonisolated static let standardNameSet = Set(standardNames)

    static func color(for tagName: String) -> Color? {
        switch tagName {
        case "Red": .red
        case "Orange": .orange
        case "Yellow": .yellow
        case "Green": .green
        case "Blue": .blue
        case "Purple": .purple
        case "Gray": .gray
        default: nil
        }
    }
}
