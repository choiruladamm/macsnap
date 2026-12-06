import Foundation

/// Pure decision for handling a request to open a recording in the Recording Editor.
nonisolated enum RecordingEditorOpenDecision: Equatable, Sendable {
    /// The editor already has this recording open; bring it forward without resetting state.
    case focusExisting
    /// A different recording was requested while an export is in progress; ask the user first.
    case confirmSwitchDuringExport
    /// Safe to load the requested recording immediately.
    case loadRecording

    static func resolve(
        requestedURL: URL,
        activeURL: URL?,
        isEditorOpen: Bool,
        canReuseActiveSession: Bool = true,
        isExporting: Bool
    ) -> RecordingEditorOpenDecision {
        guard isEditorOpen, let activeURL else {
            return .loadRecording
        }
        if isSameFile(requestedURL, activeURL) {
            return canReuseActiveSession ? .focusExisting : .loadRecording
        }
        if isExporting {
            return .confirmSwitchDuringExport
        }
        return .loadRecording
    }

    static func isSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.resolvingSymlinksInPath().standardizedFileURL == rhs.resolvingSymlinksInPath().standardizedFileURL
    }
}
