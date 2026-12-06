import Foundation

/// Records the original and Trash locations of a trashed capture file and its optional sidecars for Undo.
nonisolated struct TrashedCapture: Sendable {
    struct TrashedSidecar: Sendable {
        let originalURL: URL
        let trashedURL: URL
    }

    let item: CaptureItem
    let originalURL: URL
    let trashedURL: URL
    let sidecars: [TrashedSidecar]
}
