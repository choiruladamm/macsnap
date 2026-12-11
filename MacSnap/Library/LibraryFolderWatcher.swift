import Foundation

/// Watches one folder for added, removed, or renamed entries while a consumer iterates the stream.
/// Bursts of changes collapse into one element after `debounce` of quiet. Iteration ending (e.g. the
/// consuming task is cancelled) closes the watch, so nothing runs once no one is listening.
enum LibraryFolderWatcher {
    static let defaultDebounce: Duration = .milliseconds(400)

    static func changes(in folder: URL, debounce: Duration = defaultDebounce) -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            // A directory vnode reports `.write` when its entries change, not when an existing file's
            // contents grow, so a recording or export being written doesn't fire per write.
            let descriptor = open(folder.path, O_EVTONLY)
            guard descriptor >= 0 else {
                continuation.finish()
                return
            }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor,
                eventMask: [.write, .rename, .delete],
                queue: .main
            )
            let debouncer = TrailingDebouncer()
            source.setEventHandler {
                MainActor.assumeIsolated {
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
