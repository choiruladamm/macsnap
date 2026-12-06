import SwiftUI

/// General settings tab covering Saving, Feedback, Startup, and missing permission guidance.
struct GeneralSettingsView: View {
    @AppStorage(AppPreferences.copyToClipboardKey)
    private var copyToClipboard = AppPreferences.defaultCopyToClipboard

    @AppStorage(AppPreferences.playCaptureSoundKey)
    private var playCaptureSound = AppPreferences.defaultPlayCaptureSound

    @AppStorage(AppPreferences.showCaptureNotificationKey)
    private var showCaptureNotification = AppPreferences.defaultShowCaptureNotification

    @State private var launchAtLogin = LaunchAtLoginController()
    @State private var hasScreenPermission = ScreenPermission.isGranted

    var body: some View {
        Form {
            if !hasScreenPermission {
                Section("Permissions") {
                    LabeledContent {
                        Button("Open System Settings…", action: ScreenPermission.openSettings)
                    } label: {
                        Label("Screen Recording access required", systemImage: "lock.shield")
                        Text("Allow MacSnap to capture screenshots and read text on screen.")
                    }
                }
            }

            Section("Saving") {
                HStack {
                    LabeledContent("Save to") {
                        Label(SaveFolder.displayPath, systemImage: "folder")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(SaveFolder.displayPath)
                    }

                    Button("Reveal", action: revealSaveFolder)
                        .accessibilityLabel("Reveal Save Folder in Finder")
                }

                Toggle(isOn: $copyToClipboard) {
                    Text("Copy to clipboard")
                    Text("After every capture")
                }
            }

            Section("Feedback") {
                Toggle("Play capture sound", isOn: $playCaptureSound)
                Toggle("Show notification after capture", isOn: $showCaptureNotification)
            }

            Section("Startup") {
                Toggle("Launch at login", isOn: $launchAtLogin.isEnabled)

                if launchAtLogin.requiresApproval {
                    LabeledContent {
                        Button("Open Login Items…", action: launchAtLogin.openLoginItemsSettings)
                    } label: {
                        Text("Approval required in System Settings")
                            .foregroundStyle(.secondary)
                    }
                }

                if let errorMessage = launchAtLogin.errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: SettingsLayout.windowWidth)
        .fixedSize(horizontal: false, vertical: true)
        .task {
            refreshStatus()
            await observeAppActivation()
        }
    }

    private func refreshStatus() {
        launchAtLogin.refresh()
        hasScreenPermission = ScreenPermission.isGranted
    }

    private func revealSaveFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([SaveFolder.url])
    }

    private func observeAppActivation() async {
        for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
            refreshStatus()
        }
    }
}
