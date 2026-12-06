import Foundation

/// A Finder tag present on captures in the Library along with its capture count.
nonisolated struct LibraryTagCount: Identifiable, Equatable, Hashable, Sendable {
    let name: String
    let count: Int

    var id: String { name }
}
