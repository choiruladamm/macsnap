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
            showsMicrophoneWarning: coordinator.showsMicrophoneWarning,
            availableMicrophones: coordinator.availableMicrophones,
            selectedMicrophoneDeviceID: coordinator.selectedMicrophoneDeviceID,
            diskSpaceStatus: coordinator.diskSpaceStatus,
            actions: RecordingHUDView.Actions(
                togglePause: { Task { await coordinator.togglePause() } },
                restart: { Task { await coordinator.restart() } },
                discard: { Task { await coordinator.discard() } },
                stop: { Task { await coordinator.stop() } },
                hide: coordinator.hideControls,
                selectMicrophoneDevice: { deviceID in
                    Task { await coordinator.selectMicrophoneDevice(deviceID) }
                }
            )
        )
    }
}
