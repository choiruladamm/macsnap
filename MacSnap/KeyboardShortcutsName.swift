import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    static let captureArea = Self("captureArea", initial: .init(.one, modifiers: [.option, .shift]))
    static let captureWindow = Self("captureWindow", initial: .init(.two, modifiers: [.option, .shift]))
    static let captureScreen = Self("captureScreen", initial: .init(.three, modifiers: [.option, .shift]))
    static let grabText = Self("grabText", initial: .init(.t, modifiers: [.option, .shift]))
    static let grabTextFromClipboard = Self("grabTextFromClipboard")
    static let pinLastCapture = Self("pinLastCapture", initial: .init(.p, modifiers: [.option, .shift]))
    static let closeAllPins = Self("closeAllPins")
    static let recordArea = Self("recordArea", initial: .init(.five, modifiers: [.option, .shift]))
    static let recordWindow = Self("recordWindow", initial: .init(.six, modifiers: [.option, .shift]))
    static let recordScreen = Self("recordScreen", initial: .init(.seven, modifiers: [.option, .shift]))
    static let stopRecording = Self("stopRecording", initial: .init(.x, modifiers: [.option, .shift]))
    static let toggleRecordingControls = Self("toggleRecordingControls", initial: .init(.h, modifiers: [.option, .shift]))
    static let toggleShelf = Self("toggleShelf", initial: .init(.s, modifiers: [.option, .shift]))
}
