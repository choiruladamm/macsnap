import SwiftUI

/// Feeds `RecordingHUDView` from the live coordinator state.
struct RecordingHUDHostView: View {
    let coordinator: RecordingCoordinator
    let shortcutHint: (RecordingHUDController.ShortcutAction) -> String?

    var body: some View {
        RecordingHUDView(
            status: RecordingHUDView.Status(coordinator.state),
            elapsedTime: coordinator.formattedElapsedTime,
            isPauseTransitioning: coordinator.isPauseTransitioning,
            stopShortcut: shortcutHint(.stop),
            hideShortcut: shortcutHint(.toggleControls),
            actions: RecordingHUDView.Actions(
                togglePause: { Task { await coordinator.togglePause() } },
                restart: { Task { await coordinator.restart() } },
                discard: { Task { await coordinator.discard() } },
                stop: { Task { await coordinator.stop() } },
                hide: coordinator.hideControls
            )
        )
    }
}
