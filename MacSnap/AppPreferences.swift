import Foundation

/// Centralized `@AppStorage` keys, defaults, and readers for user preferences.
enum AppPreferences {
    static let copyToClipboardKey = "copyToClipboardAfterCapture"
    static let playCaptureSoundKey = "playCaptureSound"
    static let showCaptureNotificationKey = "showCaptureNotification"
    static let saveFolderPathKey = "saveFolderPath"
    static let recordSystemAudioKey = "recordSystemAudio"
    static let recordMicrophoneKey = "recordMicrophone"
    static let recordMicrophoneDeviceIDKey = "recordMicrophoneDeviceID"
    static let recordingCountdownKey = "recordingCountdownEnabled"
    static let recordingCountdownSecondsKey = "recordingCountdownSeconds"
    static let recordingToolbarModeKey = "recordingToolbarMode"
    static let recordingFrameRateKey = "recordingFrameRate"
    static let recordingZoomLevelKey = "recordingZoomLevel"
    static let recordingZoomStyleKey = "recordingZoomStyle"
    static let recordingZoomSensitivityKey = "recordingZoomSensitivity"
    static let recordingCursorSizeKey = "recordingCursorSize"
    static let recordingClickHighlightKey = "recordingClickHighlight"
    static let recordingHideIdleCursorKey = "recordingHideIdleCursor"
    static let recordingAutoExportKey = "recordingAutoExportOnStop"
    static let recordingExportCodecKey = "recordingExportCodec"
    static let recordingExportResolutionKey = "recordingExportResolution"
    static let recordingFrameStyleEnabledKey = "recordingFrameStyleEnabled"
    static let recordingShowControlsKey = "recordingShowControls"
    static let recordingHideNotificationsKey = "recordingHideNotifications"
    static let recordingHideDesktopIconsKey = "recordingHideDesktopIcons"
    static let recordingShowKeyboardShortcutsKey = "recordingShowKeyboardShortcuts"

    static let defaultCopyToClipboard = true
    static let defaultPlayCaptureSound = true
    static let defaultShowCaptureNotification = false
    static let defaultRecordSystemAudio = true
    static let defaultRecordMicrophone = false
    static let defaultRecordingCountdown = true
    static let defaultRecordingCountdownDuration = RecordingCountdownDuration.three
    static let defaultRecordingToolbarMode = RecordingSourceMode.area
    static let defaultRecordingFrameRate = RecordingFrameRate.fps60
    static let defaultRecordingZoomLevel = ZoomPlannerConfig.defaultZoomLevel
    static let defaultRecordingZoomStyle = ZoomStyle.clicks
    static let defaultRecordingZoomSensitivity = ZoomSensitivity.medium
    static let defaultRecordingCursorSize = RecordingCursorSize.large
    static let defaultRecordingClickHighlight = true
    static let defaultRecordingHideIdleCursor = true
    static let defaultRecordingAutoExport = false
    static let defaultRecordingExportCodec = RecordingExportCodec.h264
    static let defaultRecordingExportResolution = RecordingExportResolution.source
    static let defaultRecordingFrameStyleEnabled = false
    static let defaultRecordingShowControls = true
    static let defaultRecordingHideNotifications = true
    static let defaultRecordingHideDesktopIcons = false
    static let defaultRecordingShowKeyboardShortcuts = false

    static var copyToClipboard: Bool {
        bool(forKey: copyToClipboardKey, default: defaultCopyToClipboard)
    }

    static var playCaptureSound: Bool {
        bool(forKey: playCaptureSoundKey, default: defaultPlayCaptureSound)
    }

    static var showCaptureNotification: Bool {
        bool(forKey: showCaptureNotificationKey, default: defaultShowCaptureNotification)
    }

    static var recordSystemAudio: Bool {
        bool(forKey: recordSystemAudioKey, default: defaultRecordSystemAudio)
    }

    static var recordMicrophone: Bool {
        bool(forKey: recordMicrophoneKey, default: defaultRecordMicrophone)
    }

    static var recordMicrophoneDeviceID: String? {
        let raw = UserDefaults.standard.string(forKey: recordMicrophoneDeviceIDKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return if let raw, !raw.isEmpty {
            raw
        } else {
            nil
        }
    }

    static func setRecordMicrophoneDeviceID(_ deviceID: String?, in defaults: UserDefaults = .standard) {
        let trimmed = deviceID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            defaults.set(trimmed, forKey: recordMicrophoneDeviceIDKey)
        } else {
            defaults.removeObject(forKey: recordMicrophoneDeviceIDKey)
        }
    }

    static var recordingCountdownDuration: RecordingCountdownDuration {
        countdownDuration(from: .standard)
    }

    static func countdownDuration(from defaults: UserDefaults = .standard) -> RecordingCountdownDuration {
        let storedSeconds = (defaults.object(forKey: recordingCountdownSecondsKey) as? NSNumber)?.intValue
        let legacyEnabled = defaults.object(forKey: recordingCountdownKey) as? Bool
        return RecordingCountdownDuration.resolve(storedSeconds: storedSeconds, legacyEnabled: legacyEnabled)
    }

    static func setCountdownDuration(_ duration: RecordingCountdownDuration, in defaults: UserDefaults = .standard) {
        defaults.set(duration.rawValue, forKey: recordingCountdownSecondsKey)
        defaults.set(duration.isEnabled, forKey: recordingCountdownKey)
    }

    static func syncCountdownPreferenceIfNeeded(in defaults: UserDefaults = .standard) {
        if defaults.object(forKey: recordingCountdownSecondsKey) == nil,
           defaults.object(forKey: recordingCountdownKey) != nil {
            let resolved = countdownDuration(from: defaults)
            defaults.set(resolved.rawValue, forKey: recordingCountdownSecondsKey)
        }
    }

    static var recordingCountdownEnabled: Bool {
        recordingCountdownDuration.isEnabled
    }

    static var recordingToolbarMode: RecordingSourceMode {
        let raw = UserDefaults.standard.string(forKey: recordingToolbarModeKey) ?? ""
        return RecordingSourceMode(rawValue: raw) ?? defaultRecordingToolbarMode
    }

    static var recordingFrameRate: RecordingFrameRate {
        let raw = UserDefaults.standard.integer(forKey: recordingFrameRateKey)
        return RecordingFrameRate(rawValue: raw) ?? defaultRecordingFrameRate
    }

    static var recordingZoomLevel: Double {
        let value = UserDefaults.standard.object(forKey: recordingZoomLevelKey) as? Double ?? defaultRecordingZoomLevel
        return min(max(value, ZoomPlannerConfig.minZoomLevel), ZoomPlannerConfig.maxZoomLevel)
    }

    static var recordingZoomStyle: ZoomStyle {
        let raw = UserDefaults.standard.string(forKey: recordingZoomStyleKey) ?? ""
        return ZoomStyle(rawValue: raw) ?? defaultRecordingZoomStyle
    }

    static var recordingZoomSensitivity: ZoomSensitivity {
        let raw = UserDefaults.standard.string(forKey: recordingZoomSensitivityKey) ?? ""
        return ZoomSensitivity(rawValue: raw) ?? defaultRecordingZoomSensitivity
    }

    static var recordingCursorSize: RecordingCursorSize {
        let raw = UserDefaults.standard.string(forKey: recordingCursorSizeKey) ?? ""
        return RecordingCursorSize(rawValue: raw) ?? defaultRecordingCursorSize
    }

    static var recordingClickHighlight: Bool {
        bool(forKey: recordingClickHighlightKey, default: defaultRecordingClickHighlight)
    }

    static var recordingHideIdleCursor: Bool {
        bool(forKey: recordingHideIdleCursorKey, default: defaultRecordingHideIdleCursor)
    }

    static var recordingAutoExportOnStop: Bool {
        bool(forKey: recordingAutoExportKey, default: defaultRecordingAutoExport)
    }

    static var recordingExportCodec: RecordingExportCodec {
        let raw = UserDefaults.standard.string(forKey: recordingExportCodecKey) ?? ""
        return RecordingExportCodec(rawValue: raw) ?? defaultRecordingExportCodec
    }

    static var recordingExportResolution: RecordingExportResolution {
        let raw = UserDefaults.standard.string(forKey: recordingExportResolutionKey) ?? ""
        return RecordingExportResolution(rawValue: raw) ?? defaultRecordingExportResolution
    }

    static var recordingFrameStyleEnabled: Bool {
        bool(forKey: recordingFrameStyleEnabledKey, default: defaultRecordingFrameStyleEnabled)
    }

    static var recordingShowControls: Bool {
        bool(forKey: recordingShowControlsKey, default: defaultRecordingShowControls)
    }

    static var recordingHideNotifications: Bool {
        bool(forKey: recordingHideNotificationsKey, default: defaultRecordingHideNotifications)
    }

    static var recordingHideDesktopIcons: Bool {
        bool(forKey: recordingHideDesktopIconsKey, default: defaultRecordingHideDesktopIcons)
    }

    static var recordingShowKeyboardShortcuts: Bool {
        bool(forKey: recordingShowKeyboardShortcutsKey, default: defaultRecordingShowKeyboardShortcuts)
    }

    static var recordingCaptureFilterOptions: RecordingCaptureFilterOptions {
        RecordingCaptureFilterOptions(
            hideNotifications: recordingHideNotifications,
            hideDesktopIcons: recordingHideDesktopIcons
        )
    }

    static var recordingExportConfig: RecordingExportConfig {
        RecordingExportConfig(
            codec: recordingExportCodec,
            resolution: recordingExportResolution,
            autoZoomEnabled: true,
            plannerConfig: .forSensitivity(
                recordingZoomSensitivity,
                zoomLevel: recordingZoomLevel,
                style: recordingZoomStyle
            ),
            cursorStyle: RecordingCursorStyle(
                size: recordingCursorSize,
                showClickHighlight: recordingClickHighlight,
                hideWhenIdle: recordingHideIdleCursor,
                idleHideDelaySeconds: RecordingCursorStyle.default.idleHideDelaySeconds,
                smoothingEnabled: true
            ),
            frameStyle: recordingFrameStyleEnabled ? .framedDefault : .none
        )
    }

    static var saveFolderPath: String? {
        let raw = UserDefaults.standard.string(forKey: saveFolderPathKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return if let raw, !raw.isEmpty {
            raw
        } else {
            nil
        }
    }

    static func setSaveFolderPath(_ path: String?) {
        let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            UserDefaults.standard.set(trimmed, forKey: saveFolderPathKey)
        } else {
            UserDefaults.standard.removeObject(forKey: saveFolderPathKey)
        }
    }

    private static func bool(forKey key: String, default defaultValue: Bool) -> Bool {
        if let value = UserDefaults.standard.object(forKey: key) as? Bool {
            value
        } else {
            defaultValue
        }
    }
}
