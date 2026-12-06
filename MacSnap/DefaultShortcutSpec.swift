import AppKit
import Foundation

/// Pure description of a default global keyboard shortcut, used both to construct
/// `KeyboardShortcuts.Name` entries and to test that no two defaults clash.
nonisolated struct DefaultShortcutSpec: Equatable, Hashable, Sendable {
    let name: String
    let keyCode: Int?
    let modifiersRawValue: UInt

    init(name: String, keyCode: Int? = nil, modifiers: NSEvent.ModifierFlags = []) {
        self.name = name
        self.keyCode = keyCode
        self.modifiersRawValue = modifiers.intersection(.deviceIndependentFlagsMask).rawValue
    }

    var modifiers: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: modifiersRawValue)
    }

    struct Binding: Equatable, Hashable, Sendable {
        let keyCode: Int
        let modifiersRawValue: UInt
    }

    var bindingKey: Binding? {
        guard let keyCode else { return nil }
        return Binding(keyCode: keyCode, modifiersRawValue: modifiersRawValue)
    }
}
