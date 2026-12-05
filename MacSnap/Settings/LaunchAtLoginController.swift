import Observation
import ServiceManagement

/// Reflects and updates the app's Launch at Login registration via `SMAppService.mainApp`.
@Observable
final class LaunchAtLoginController {
    private(set) var status: SMAppService.Status
    private(set) var errorMessage: String?

    init() {
        self.status = SMAppService.mainApp.status
    }

    var isEnabled: Bool {
        get {
            status == .enabled || status == .requiresApproval
        }
        set {
            setEnabled(newValue)
        }
    }

    var requiresApproval: Bool {
        status == .requiresApproval
    }

    func refresh() {
        let currentStatus = SMAppService.mainApp.status
        status = currentStatus
        if currentStatus == .enabled || currentStatus == .notRegistered {
            errorMessage = nil
        }
    }

    func setEnabled(_ enabled: Bool) {
        errorMessage = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            let currentStatus = SMAppService.mainApp.status
            status = currentStatus
            // Treat `.requiresApproval` as a guided approval state rather than an unexpected failure.
            if currentStatus != .requiresApproval {
                errorMessage = error.localizedDescription
            }
            return
        }
        status = SMAppService.mainApp.status
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
