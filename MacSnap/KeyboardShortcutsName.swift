import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    static let captureArea = Self(spec: DefaultShortcutCatalog.captureArea)
    static let captureWindow = Self(spec: DefaultShortcutCatalog.captureWindow)
    static let captureScreen = Self(spec: DefaultShortcutCatalog.captureScreen)
    static let grabText = Self(spec: DefaultShortcutCatalog.grabText)
    static let grabTextFromClipboard = Self(spec: DefaultShortcutCatalog.grabTextFromClipboard)
    static let pinLastCapture = Self(spec: DefaultShortcutCatalog.pinLastCapture)
    static let closeAllPins = Self(spec: DefaultShortcutCatalog.closeAllPins)
    static let openRecordingToolbar = Self(spec: DefaultShortcutCatalog.openRecordingToolbar)
    static let recordArea = Self(spec: DefaultShortcutCatalog.recordArea)
    static let recordWindow = Self(spec: DefaultShortcutCatalog.recordWindow)
    static let recordScreen = Self(spec: DefaultShortcutCatalog.recordScreen)
    static let stopRecording = Self(spec: DefaultShortcutCatalog.stopRecording)
    static let toggleRecordingControls = Self(spec: DefaultShortcutCatalog.toggleRecordingControls)
    static let toggleShelf = Self(spec: DefaultShortcutCatalog.toggleShelf)

    private init(spec: DefaultShortcutSpec) {
        if let keyCode = spec.keyCode {
            self.init(
                spec.name,
                initial: .init(KeyboardShortcuts.Key(rawValue: keyCode), modifiers: spec.modifiers)
            )
        } else {
            self.init(spec.name)
        }
    }
}
