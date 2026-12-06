import AppKit
import Carbon.HIToolbox
import Foundation

/// Single source of truth for MacSnap's global shortcut names and initial key bindings.
nonisolated enum DefaultShortcutCatalog {
    static let captureArea = DefaultShortcutSpec(name: "captureArea", keyCode: kVK_ANSI_1, modifiers: [.option, .shift])
    static let captureWindow = DefaultShortcutSpec(name: "captureWindow", keyCode: kVK_ANSI_2, modifiers: [.option, .shift])
    static let captureScreen = DefaultShortcutSpec(name: "captureScreen", keyCode: kVK_ANSI_3, modifiers: [.option, .shift])
    static let grabText = DefaultShortcutSpec(name: "grabText", keyCode: kVK_ANSI_T, modifiers: [.option, .shift])
    static let grabTextFromClipboard = DefaultShortcutSpec(name: "grabTextFromClipboard")
    static let pinLastCapture = DefaultShortcutSpec(name: "pinLastCapture", keyCode: kVK_ANSI_P, modifiers: [.option, .shift])
    static let closeAllPins = DefaultShortcutSpec(name: "closeAllPins")
    static let openRecordingToolbar = DefaultShortcutSpec(name: "openRecordingToolbar", keyCode: kVK_ANSI_R, modifiers: [.option, .shift])
    static let recordArea = DefaultShortcutSpec(name: "recordArea", keyCode: kVK_ANSI_5, modifiers: [.option, .shift])
    static let recordWindow = DefaultShortcutSpec(name: "recordWindow", keyCode: kVK_ANSI_6, modifiers: [.option, .shift])
    static let recordScreen = DefaultShortcutSpec(name: "recordScreen", keyCode: kVK_ANSI_7, modifiers: [.option, .shift])
    static let stopRecording = DefaultShortcutSpec(name: "stopRecording", keyCode: kVK_ANSI_X, modifiers: [.option, .shift])
    static let toggleRecordingControls = DefaultShortcutSpec(name: "toggleRecordingControls", keyCode: kVK_ANSI_H, modifiers: [.option, .shift])
    static let toggleShelf = DefaultShortcutSpec(name: "toggleShelf", keyCode: kVK_ANSI_S, modifiers: [.option, .shift])

    static let all: [DefaultShortcutSpec] = [
        captureArea,
        captureWindow,
        captureScreen,
        grabText,
        grabTextFromClipboard,
        pinLastCapture,
        closeAllPins,
        openRecordingToolbar,
        recordArea,
        recordWindow,
        recordScreen,
        stopRecording,
        toggleRecordingControls,
        toggleShelf,
    ]
}
