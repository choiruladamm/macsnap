import SwiftUI

/// Floating recording controls: live dot and timer, then Pause/Resume, Restart, Discard, Stop and Hide.
/// Pure value view so it can be rendered for any state; `RecordingHUDHostView` feeds it live data.
struct RecordingHUDView: View {
    enum Status: Equatable {
        case starting
        case recording
        case paused

        init(_ state: RecordingState) {
            switch state {
            case .recording: self = .recording
            case .paused: self = .paused
            case .idle, .selecting, .countdown, .starting, .stopping: self = .starting
            }
        }
    }

    struct Actions {
        var togglePause: () -> Void = {}
        var restart: () -> Void = {}
        var discard: () -> Void = {}
        var stop: () -> Void = {}
        var hide: () -> Void = {}
        var selectMicrophoneDevice: (String?) -> Void = { _ in }
    }

    let status: Status
    let elapsedTime: String
    var isPauseTransitioning = false
    var stopShortcut: String?
    var hideShortcut: String?
    var showsMicrophoneWarning = false
    var availableMicrophones: [RecordingAudioInputDevice] = []
    var selectedMicrophoneDeviceID: String?
    var diskSpaceStatus: RecordingDiskSpaceStatus = .sufficient
    var actions = Actions()

    @State private var isConfirmingDiscard = false

    private var isLive: Bool {
        status != .starting
    }

    var body: some View {
        VStack(spacing: 6) {
            controlBar

            if showsMicrophoneWarning {
                RecordingHUDMicWarningView(
                    selectedDeviceID: selectedMicrophoneDeviceID,
                    devices: availableMicrophones,
                    onSelectDevice: actions.selectMicrophoneDevice
                )
            }

            if diskSpaceStatus.showsWarning {
                RecordingDiskSpaceWarningView(status: diskSpaceStatus)
            }
        }
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recording controls")
    }

    private var controlBar: some View {
        HStack(spacing: 2) {
            RecordingHUDStatusView(status: status, elapsedTime: elapsedTime)
                .padding(.leading, 12)
                .padding(.trailing, 6)

            Divider()
                .frame(height: 18)
                .padding(.horizontal, 4)

            Button(
                status == .paused ? "Resume" : "Pause",
                systemImage: status == .paused ? "play.fill" : "pause.fill",
                action: actions.togglePause
            )
            .help(status == .paused ? "Resume recording" : "Pause recording")
            .disabled(!isLive || isPauseTransitioning)

            // Full-circle arrow reads as "restart"; `arrow.counterclockwise` read as Undo.
            Button("Restart recording", systemImage: "arrow.trianglehead.counterclockwise", action: actions.restart)
                .help("Restart recording")
                .disabled(!isLive)

            Button("Discard", systemImage: "trash") {
                isConfirmingDiscard = true
            }
            .help("Discard recording")
            .onChange(of: status) { _, newStatus in
                // The take ended (stop hotkey, menu, restart): don't leave the question open for the next one.
                if newStatus == .starting {
                    isConfirmingDiscard = false
                }
            }
            .popover(isPresented: $isConfirmingDiscard, arrowEdge: .bottom) {
                RecordingHUDDiscardConfirmation(
                    onKeep: { isConfirmingDiscard = false },
                    onDiscard: {
                        isConfirmingDiscard = false
                        actions.discard()
                    }
                )
            }

            Button("Stop", systemImage: "stop.fill", action: actions.stop)
                .buttonStyle(RecordingHUDButtonStyle(isProminent: true))
                .help(Self.tooltip("Stop recording", shortcut: stopShortcut))
                .disabled(!isLive)

            Divider()
                .frame(height: 18)
                .padding(.horizontal, 4)

            Button("Hide Controls", systemImage: "eye.slash", action: actions.hide)
                .help(Self.tooltip("Hide controls (recording continues)", shortcut: hideShortcut))
                .padding(.trailing, 6)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(RecordingHUDButtonStyle())
        .frame(height: 40)
        .fixedSize()
        .modifier(RecordingHUDBackground())
    }

    private static func tooltip(_ text: String, shortcut: String?) -> String {
        if let shortcut, !shortcut.isEmpty {
            "\(text) (\(shortcut))"
        } else {
            text
        }
    }
}
