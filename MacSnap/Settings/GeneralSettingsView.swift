import SwiftUI

/// General settings tab covering Saving, Feedback, Startup, and missing permission guidance.
struct GeneralSettingsView: View {
    let saveFolder: SaveFolderStore

    @AppStorage(AppPreferences.copyToClipboardKey)
    private var copyToClipboard = AppPreferences.defaultCopyToClipboard

    @AppStorage(AppPreferences.playCaptureSoundKey)
    private var playCaptureSound = AppPreferences.defaultPlayCaptureSound

    @AppStorage(AppPreferences.showCaptureNotificationKey)
    private var showCaptureNotification = AppPreferences.defaultShowCaptureNotification

    @State private var launchAtLogin = LaunchAtLoginController()
    @State private var hasScreenPermission = ScreenPermission.isGranted
    @State private var isChoosingFolder = false

    init(saveFolder: SaveFolderStore = .shared) {
        self.saveFolder = saveFolder
    }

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
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Save to")

                        Label(saveFolder.displayPath, systemImage: "folder")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(saveFolder.fullPath)
                    }
                    .accessibilityElement(children: .combine)

                    Spacer(minLength: 8)

                    Button("Change…", action: chooseSaveFolder)
                        .disabled(isChoosingFolder)
                        .accessibilityLabel("Change Save Folder")

                    Button("Reveal", action: revealSaveFolder)
                        .accessibilityLabel("Reveal Save Folder in Finder")
                }

                if saveFolder.isCustom {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Default folder")

                            Text(SaveFolder.defaultDisplayPath)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .accessibilityElement(children: .combine)

                        Spacer(minLength: 8)

                        Button("Reset to Default", action: saveFolder.resetToDefault)
                            .accessibilityLabel("Reset Save Folder to Default")
                    }
                }

                if let statusMessage = saveFolder.statusMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Label {
                            Text(statusMessage)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)

                        Spacer(minLength: 8)

                        Button("Dismiss", systemImage: "xmark", action: saveFolder.dismissStatusMessage)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help("Dismiss message")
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
        saveFolder.refresh(postNotification: true)
        launchAtLogin.refresh()
        hasScreenPermission = ScreenPermission.isGranted
    }

    private func chooseSaveFolder() {
        guard !isChoosingFolder else { return }
        isChoosingFolder = true
        Task {
            defer { isChoosingFolder = false }
            let panel = NSOpenPanel()
            panel.title = "Choose Save Folder"
            panel.message = "Existing captures stay in their current folder."
            panel.prompt = "Choose"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = true
            panel.directoryURL = saveFolder.url

            let response: NSApplication.ModalResponse = if let window = NSApp.keyWindow {
                await panel.beginSheetModal(for: window)
            } else {
                panel.runModal()
            }
            guard response == .OK, let selectedURL = panel.url else { return }
            saveFolder.chooseFolder(selectedURL)
        }
    }

    private func revealSaveFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([SaveFolder.resolveURL()])
    }

    private func observeAppActivation() async {
        for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
            refreshStatus()
        }
    }
}
