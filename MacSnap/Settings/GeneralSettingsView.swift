import SwiftUI

/// General settings tab covering Saving, Feedback, and Startup preferences.
struct GeneralSettingsView: View {
    @AppStorage(AppPreferences.copyToClipboardKey)
    private var copyToClipboard = AppPreferences.defaultCopyToClipboard

    @AppStorage(AppPreferences.playCaptureSoundKey)
    private var playCaptureSound = AppPreferences.defaultPlayCaptureSound

    @AppStorage(AppPreferences.showCaptureNotificationKey)
    private var showCaptureNotification = AppPreferences.defaultShowCaptureNotification

    @State private var launchAtLogin = LaunchAtLoginController()

    var body: some View {
        Form {
            Section("Saving") {
                LabeledContent("Save to") {
                    HStack {
                        Label(SaveFolder.displayPath, systemImage: "folder")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(SaveFolder.displayPath)

                        Button("Reveal", action: revealSaveFolder)
                            .accessibilityLabel("Reveal Save Folder in Finder")
                    }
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
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: SettingsLayout.windowWidth)
        .fixedSize(horizontal: false, vertical: true)
        .task {
            launchAtLogin.refresh()
            await observeAppActivation()
        }
    }

    private func revealSaveFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([SaveFolder.url])
    }

    private func observeAppActivation() async {
        for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
            launchAtLogin.refresh()
        }
    }
}
