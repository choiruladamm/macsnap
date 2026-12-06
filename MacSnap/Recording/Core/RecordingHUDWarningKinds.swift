import Foundation

/// Distinct live warning kinds surfaced on the recording HUD during a take.
/// Tracked per kind so hiding the HUD dismisses already-seen warning kinds for the rest of the take
/// while still allowing a genuinely new warning kind to re-reveal the HUD.
nonisolated struct RecordingHUDWarningKinds: OptionSet, Equatable, Hashable, Sendable {
    let rawValue: UInt8

    static let micSilence = RecordingHUDWarningKinds(rawValue: 1 << 0)
    static let micMuted = RecordingHUDWarningKinds(rawValue: 1 << 1)
    static let micDisconnected = RecordingHUDWarningKinds(rawValue: 1 << 2)
    static let lowDiskSpace = RecordingHUDWarningKinds(rawValue: 1 << 3)

    init(rawValue: UInt8) {
        self.rawValue = rawValue
    }
}
