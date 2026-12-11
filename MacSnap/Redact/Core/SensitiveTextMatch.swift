import Foundation

/// One sensitive substring found by `SensitiveTextRules`, as a range into the scanned string.
nonisolated struct SensitiveTextMatch: Equatable, Sendable {
    let kind: SensitiveTextKind
    let range: Range<String.Index>
}
