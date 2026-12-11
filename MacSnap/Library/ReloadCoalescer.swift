import Foundation

/// Runs one async job at a time. A request that arrives while a job runs can ask for a follow-up run,
/// so work started before a change still ends with a run that sees it. Any number of such requests
/// during one run collapse into a single follow-up run.
final class ReloadCoalescer {
    private var activeTask: Task<Void, Never>?
    private var isFollowUpPending = false

    /// Runs `work`, or joins the run in flight. With `followUpIfBusy`, a busy call schedules one more run
    /// after the current one and returns once that run is done.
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
        }
        activeTask = task
        await task.value
        if activeTask == task {
            activeTask = nil
        }
    }

    /// Cancels the run in flight and drops any pending follow-up; the next `run` starts fresh.
    func cancel() {
        activeTask?.cancel()
        activeTask = nil
        isFollowUpPending = false
    }
}
