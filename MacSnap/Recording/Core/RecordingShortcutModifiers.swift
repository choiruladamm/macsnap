import CoreGraphics
import Foundation

/// Modifier keys relevant to keyboard-shortcut overlay recording, ordered per Apple macOS HIG (`⌃⌥⇧⌘`).
nonisolated struct RecordingShortcutModifiers: OptionSet, Equatable, Hashable, Sendable {
    let rawValue: UInt8

    static let control = RecordingShortcutModifiers(rawValue: 1 << 0)
    static let option = RecordingShortcutModifiers(rawValue: 1 << 1)
    static let shift = RecordingShortcutModifiers(rawValue: 1 << 2)
    static let command = RecordingShortcutModifiers(rawValue: 1 << 3)

    init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    init(cgEventFlags flags: CGEventFlags) {
        var result: RecordingShortcutModifiers = []
        if flags.contains(.maskControl) { result.insert(.control) }
        if flags.contains(.maskAlternate) { result.insert(.option) }
        if flags.contains(.maskShift) { result.insert(.shift) }
        if flags.contains(.maskCommand) { result.insert(.command) }
        self = result
    }

    /// True when Command (`⌘`) or Control (`⌃`) is held.
    /// Option-only (`⌥`) is excluded for character keys because many layouts use `⌥` to type characters
    /// (e.g. German `⌥L` → `@`, Polish `⌥A` → `ą`, US `⌥E` dead key, `⌥G` → `©`, `⌥2` → `™`).
    var hasCommandOrControl: Bool {
        !intersection([.control, .command]).isEmpty
    }

    /// True when any shortcut modifier (`⌃`, `⌥`, or `⌘`) is held (used to gate `⌫`/`⌦`).
    var hasNonShiftModifier: Bool {
        !intersection([.control, .option, .command]).isEmpty
    }

    /// Standard macOS display prefix in HIG order: Control, Option, Shift, Command.
    var displayPrefix: String {
        var result = ""
        if contains(.control) { result.append("⌃") }
        if contains(.option) { result.append("⌥") }
        if contains(.shift) { result.append("⇧") }
        if contains(.command) { result.append("⌘") }
        return result
    }
}
