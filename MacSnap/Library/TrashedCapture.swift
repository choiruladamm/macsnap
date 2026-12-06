import Foundation

/// Records the original and Trash locations of a trashed capture PNG and its optional OCR sidecar for Undo.
nonisolated struct TrashedCapture: Sendable {
    let item: CaptureItem
    let originalURL: URL
    let trashedURL: URL
    let originalSidecarURL: URL?
    let trashedSidecarURL: URL?
}
