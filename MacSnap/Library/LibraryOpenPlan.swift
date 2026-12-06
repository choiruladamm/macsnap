import Foundation

/// Pure routing result for opening one or more Library captures via double-click or Return.
/// A single editable master recording routes to MacSnap's Recording Editor; screenshots, zoomed exports,
/// videos without an `.events.json` sidecar, and multi-selections open in the default app.
nonisolated struct LibraryOpenPlan: Equatable, Sendable {
    let editorRecordingURL: URL?
    let defaultAppURLs: [URL]

    static func resolve(for items: [CaptureItem]) -> LibraryOpenPlan {
        guard !items.isEmpty else {
            return LibraryOpenPlan(editorRecordingURL: nil, defaultAppURLs: [])
        }

        if items.count == 1, let single = items.first, single.canEditInRecordingEditor {
            return LibraryOpenPlan(editorRecordingURL: single.url, defaultAppURLs: [])
        }

        return LibraryOpenPlan(
            editorRecordingURL: nil,
            defaultAppURLs: items.map(\.url)
        )
    }
}
