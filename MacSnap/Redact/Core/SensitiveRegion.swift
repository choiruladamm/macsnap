import CoreGraphics

/// Image-space area holding one sensitive substring.
/// `rect` is in pixels of the scanned `CGImage`, origin at the top-left corner.
nonisolated struct SensitiveRegion: Equatable, Sendable {
    let kind: SensitiveTextKind
    let rect: CGRect
}
