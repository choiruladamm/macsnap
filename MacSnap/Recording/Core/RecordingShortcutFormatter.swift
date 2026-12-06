import Carbon.HIToolbox
import Foundation

/// Privacy-first keyboard shortcut formatter for optional recording overlays.
///
/// Privacy guarantees:
/// - Returns `nil` whenever macOS Secure Event Input is active (`IsSecureEventInputEnabled()`).
/// - Never records plain typing (letters, digits, symbols, or Space without `⌘`/`⌃`, including `⇧`-only and `⌥`-only combos).
/// - Character keys (letters, digits, symbols, Space) require `⌘` or `⌃` (with or without `⌥`/`⇧`), so Option-typed
///   characters on international/US layouts (`@`, `ą`, `©`, `™`, dead keys, NBSP) are never captured.
/// - Delete keys (`⌫`, `⌦`) require a modifier (`⌘`, `⌥`, or `⌃`); bare `⌫`/`⌦` is never recorded.
/// - Navigation/action special keys (Return, Esc, Tab, arrows, Home/End/PageUp/PageDown, F-keys) are recorded
///   with or without modifiers.
/// - Emits display glyphs (`"⌘C"`, `"⇧⌘4"`, `"⌥←"`, `"⌥⌫"`), never raw key codes.
nonisolated enum RecordingShortcutFormatter {
    private static let modifierOnlyKeyCodes: Set<UInt16> = [
        UInt16(kVK_Command),
        UInt16(kVK_RightCommand),
        UInt16(kVK_Shift),
        UInt16(kVK_RightShift),
        UInt16(kVK_CapsLock),
        UInt16(kVK_Option),
        UInt16(kVK_RightOption),
        UInt16(kVK_Control),
        UInt16(kVK_RightControl),
        UInt16(kVK_Function),
    ]

    /// Delete keys are recorded only when modified (`⌘`/`⌥`/`⌃`), never bare while typing.
    private static let modifiedOnlySpecialKeyGlyphs: [UInt16: String] = [
        UInt16(kVK_Delete): "⌫",
        UInt16(kVK_ForwardDelete): "⌦",
    ]

    private static let specialKeyGlyphs: [UInt16: String] = [
        UInt16(kVK_Return): "↩",
        UInt16(kVK_ANSI_KeypadEnter): "⌤",
        UInt16(kVK_Escape): "⎋",
        UInt16(kVK_Tab): "⇥",
        UInt16(kVK_LeftArrow): "←",
        UInt16(kVK_RightArrow): "→",
        UInt16(kVK_DownArrow): "↓",
        UInt16(kVK_UpArrow): "↑",
        UInt16(kVK_Home): "↖",
        UInt16(kVK_End): "↘",
        UInt16(kVK_PageUp): "⇞",
        UInt16(kVK_PageDown): "⇟",
        UInt16(kVK_F1): "F1",
        UInt16(kVK_F2): "F2",
        UInt16(kVK_F3): "F3",
        UInt16(kVK_F4): "F4",
        UInt16(kVK_F5): "F5",
        UInt16(kVK_F6): "F6",
        UInt16(kVK_F7): "F7",
        UInt16(kVK_F8): "F8",
        UInt16(kVK_F9): "F9",
        UInt16(kVK_F10): "F10",
        UInt16(kVK_F11): "F11",
        UInt16(kVK_F12): "F12",
        UInt16(kVK_F13): "F13",
        UInt16(kVK_F14): "F14",
        UInt16(kVK_F15): "F15",
        UInt16(kVK_F16): "F16",
        UInt16(kVK_F17): "F17",
        UInt16(kVK_F18): "F18",
        UInt16(kVK_F19): "F19",
        UInt16(kVK_F20): "F20",
    ]

    /// True while macOS Secure Event Input (password fields, keychain prompts, etc.) is active.
    @MainActor
    static var isSecureInputEnabled: Bool {
        IsSecureEventInputEnabled()
    }

    /// Formats a key press into a display-only shortcut string, or `nil` if it must not be recorded.
    static func format(
        keyCode: UInt16,
        modifiers: RecordingShortcutModifiers,
        isSecureInputEnabled: Bool,
        isAutoRepeat: Bool = false,
        keyCapResolver: (UInt16) -> String?
    ) -> String? {
        guard !isSecureInputEnabled, !isAutoRepeat else { return nil }
        guard !modifierOnlyKeyCodes.contains(keyCode) else { return nil }

        if let deleteGlyph = modifiedOnlySpecialKeyGlyphs[keyCode] {
            guard modifiers.hasNonShiftModifier else { return nil }
            return modifiers.displayPrefix + deleteGlyph
        }

        if let specialGlyph = specialKeyGlyphs[keyCode] {
            return modifiers.displayPrefix + specialGlyph
        }

        // Character keys (letters, digits, symbols, Space) require ⌘ or ⌃ — never bare, ⇧-only, or ⌥-only.
        guard modifiers.hasCommandOrControl else { return nil }

        if keyCode == UInt16(kVK_Space) {
            return modifiers.displayPrefix + "Space"
        }

        guard let rawKeyCap = keyCapResolver(keyCode),
              let cleanedKeyCap = sanitizeKeyCap(rawKeyCap) else {
            return nil
        }
        return modifiers.displayPrefix + cleanedKeyCap
    }

    /// Resolves the unshifted keycap glyph for `keyCode` using the current macOS keyboard layout
    /// (`TISCopyCurrentKeyboardLayoutInputSource` + `UCKeyTranslate`), falling back to the current
    /// ASCII-capable layout when an IME provides no `uchr` table.
    @MainActor
    static func currentLayoutKeyCap(for keyCode: UInt16) -> String? {
        if let primary = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
           let glyph = translateKeyCap(keyCode: keyCode, inputSource: primary) {
            return glyph
        }
        if let fallback = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
           let glyph = translateKeyCap(keyCode: keyCode, inputSource: fallback) {
            return glyph
        }
        return nil
    }

    /// Translates `keyCode` using raw `uchr` layout data (also useful for testing specific layouts).
    static func translateKeyCap(keyCode: UInt16, layoutData: Data, keyboardType: UInt32) -> String? {
        guard !layoutData.isEmpty else { return nil }
        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var actualLength = 0

        let status: OSStatus = layoutData.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return OSStatus(paramErr) }
            let layoutPointer = baseAddress.assumingMemoryBound(to: UCKeyboardLayout.self)
            return UCKeyTranslate(
                layoutPointer,
                keyCode,
                UInt16(kUCKeyActionDisplay),
                0,
                keyboardType,
                OptionBits(kUCKeyTranslateNoDeadKeysMask),
                &deadKeyState,
                chars.count,
                &actualLength,
                &chars
            )
        }

        guard status == noErr, actualLength > 0 else { return nil }
        let rawString = String(utf16CodeUnits: chars, count: actualLength)
        return sanitizeKeyCap(rawString)
    }

    @MainActor
    private static func translateKeyCap(keyCode: UInt16, inputSource: TISInputSource) -> String? {
        guard let rawProperty = TISGetInputSourceProperty(inputSource, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let cfData = Unmanaged<CFData>.fromOpaque(rawProperty).takeUnretainedValue()
        return translateKeyCap(keyCode: keyCode, layoutData: cfData as Data, keyboardType: UInt32(LMGetKbdType()))
    }

    private static func sanitizeKeyCap(_ raw: String) -> String? {
        let filteredScalars = raw.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0)
        }
        let cleaned = String(String.UnicodeScalarView(filteredScalars))
        guard !cleaned.isEmpty else { return nil }
        return cleaned.uppercased()
    }
}
