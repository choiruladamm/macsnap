import SwiftUI

/// Menu bar status item label showing the default MacSnap icon when idle and live recording state + elapsed time while active.
struct MenuBarLabel: View {
    let recordingStore: RecordingCoordinator

    var body: some View {
        let label = Self.accessibilityLabel(
            for: recordingStore.state,
            formattedElapsedTime: recordingStore.formattedElapsedTime
        )

        labelContent(accessibilityLabel: label)
            .task(id: label) {
                // Allow MenuBarExtra to finish updating NSStatusBarButton's image/title before syncing AX properties.
                await Task.yield()
                Self.syncStatusItemAccessibilityLabel(label)
            }
    }

    @ViewBuilder
    private func labelContent(accessibilityLabel label: String) -> some View {
        switch recordingStore.state {
        case .idle, .selecting:
            Image("MenuBarIcon")
                .accessibilityLabel(label)
        case let .countdown(remaining, _):
            HStack(spacing: 4) {
                Image(systemName: "record.circle")
                Text(remaining, format: .number)
                    .monospacedDigit()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
        case .starting:
            HStack(spacing: 4) {
                Image(systemName: "record.circle")
                Text("Starting…")
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
        case .recording:
            HStack(spacing: 4) {
                Image(systemName: "record.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .red)
                Text(recordingStore.formattedElapsedTime)
                    .monospacedDigit()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
        case .paused:
            HStack(spacing: 4) {
                Image(systemName: "pause.circle.fill")
                Text(recordingStore.formattedElapsedTime)
                    .monospacedDigit()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
        case .stopping:
            HStack(spacing: 4) {
                Image(systemName: "record.circle")
                Text("Saving…")
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
        }
    }

    nonisolated static func accessibilityLabel(
        for state: RecordingState,
        formattedElapsedTime: String
    ) -> String {
        switch state {
        case .idle, .selecting:
            "MacSnap"
        case let .countdown(remaining, _):
            "Recording starts in \(remaining)"
        case .starting:
            "Starting recording"
        case .recording:
            "Recording, \(formattedElapsedTime)"
        case .paused:
            "Recording paused, \(formattedElapsedTime)"
        case .stopping:
            "Saving recording"
        }
    }

    /// Propagates the accessibility label directly to the underlying `NSStatusBarButton` and its cell
    /// because SwiftUI's `MenuBarExtra` drops `.accessibilityLabel` applied to multi-child `HStack` labels.
    private static func syncStatusItemAccessibilityLabel(_ label: String) {
        guard let app = NSApp else { return }
        for window in app.windows {
            guard let button = findStatusBarButton(in: window.contentView) else { continue }
            button.setAccessibilityLabel(label)
        }
    }

    private static func findStatusBarButton(in view: NSView?) -> NSStatusBarButton? {
        guard let view else { return nil }
        if let button = view as? NSStatusBarButton {
            return button
        }
        for subview in view.subviews {
            if let found = findStatusBarButton(in: subview) {
                return found
            }
        }
        return nil
    }
}
