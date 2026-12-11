import Foundation

/// Watches one folder for added, removed, or renamed entries. Bursts of changes collapse into one
/// callback after `debounce` of quiet. Everything stops when the calling task is cancelled, so nothing
/// runs once no one is listening.
enum LibraryFolderWatcher {
    static let defaultDebounce: Duration = .milliseconds(400)
    private static let maxFailedOpens = 5

    /// Calls `onChange` after each burst of entry changes in `folder` until the calling task is cancelled.
    /// If the folder is renamed, deleted, or replaced, calls `onChange` and starts watching whatever now
    /// sits at that path, so a folder recreated at the same path keeps refreshing.
    static func watch(
        _ folder: URL,
        debounce: Duration = defaultDebounce,
        retryDelay: Duration = .seconds(1),
        onChange: () async -> Void
    ) async {
        var failedOpens = 0
        while !Task.isCancelled {
            guard let changes = changes(in: folder, debounce: debounce) else {
                // ponytail: stops after a few tries while the path can't be opened; a save-folder switch
                // or reopening the Library starts a new watch. Add a parent-folder watch if that falls short.
                failedOpens += 1
                guard failedOpens < maxFailedOpens else { return }
                try? await Task.sleep(for: retryDelay)
                continue
            }
            failedOpens = 0
            for await _ in changes {
                await onChange()
            }
            guard !Task.isCancelled else { return }
            // The stream ended because the watched folder was renamed or deleted.
            await onChange()
        }
    }

    /// One watch on the folder's current vnode, or nil if it can't be opened. Ends when that vnode is
    /// renamed or deleted, or when iteration stops.
    static func changes(in folder: URL, debounce: Duration = defaultDebounce) -> AsyncStream<Void>? {
        // A directory vnode reports `.write` when its entries change, not when an existing file's
        // contents grow, so a recording or export being written doesn't fire per write.
        let descriptor = open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete],
            queue: .main
        )
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let debouncer = TrailingDebouncer()
            source.setEventHandler {
                MainActor.assumeIsolated {
                    if !source.data.isDisjoint(with: [.rename, .delete]) {
                        debouncer.cancel()
                        continuation.finish()
                        return
                    }
                    debouncer.schedule(after: debounce) {
                        continuation.yield()
                    }
                }
            }
            source.setCancelHandler {
                close(descriptor)
            }
            continuation.onTermination = { _ in
                source.cancel()
                Task { @MainActor in debouncer.cancel() }
            }
            source.resume()
        }
    }
}

private final class TrailingDebouncer {
    private var pending: Task<Void, Never>?

    func schedule(after delay: Duration, _ action: @escaping @MainActor () -> Void) {
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            action()
        }
    }

    func cancel() {
        pending?.cancel()
        pending = nil
    }
}
