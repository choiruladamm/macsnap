import Foundation

/// Runs one async job at a time. A request that arrives while a job runs can ask for a follow-up run,
/// so work started before a change still ends with a run that sees it. Any number of such requests
/// during one run collapse into a single follow-up run.
final class ReloadCoalescer {
    private var activeTask: Task<Void, Never>?
    private var isFollowUpPending = false

    /// Runs `work`, or joins the run in flight. With `followUpIfBusy`, a busy call schedules one more run
    /// after the current one and returns once that run is done.
    /// Don't call `run` from inside `work`: it would wait on its own run and never return.
    func run(followUpIfBusy: Bool, _ work: @escaping @MainActor () async -> Void) async {
        if let activeTask {
            if followUpIfBusy {
                isFollowUpPending = true
            }
            await activeTask.value
            return
        }

        let task = Task {
            repeat {
                isFollowUpPending = false
                await work()
            } while isFollowUpPending && !Task.isCancelled
            // Clear in the same step as the last pending check, so a request arriving after it starts a
            // new run instead of joining one that already finished. A cancelled run was already replaced.
            if !Task.isCancelled {
                activeTask = nil
            }
        }
        activeTask = task
        await task.value
    }

    /// Cancels the run in flight and drops any pending follow-up; the next `run` starts fresh.
    func cancel() {
        activeTask?.cancel()
        activeTask = nil
        isFollowUpPending = false
    }
}
