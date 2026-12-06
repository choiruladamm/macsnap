import CoreGraphics
import Foundation

/// Pure selection result mapping into `SCContentFilter(display:excludingApplications:exceptingWindows:)`.
///
/// For `excludingApplications:exceptingWindows:`, apps in `excludedApplicationProcessIDs` have all of
/// their current and future windows excluded, while windows in `exceptedWindowIDs` whose owning app is
/// *not* in `excludedApplicationProcessIDs` are excluded individually (e.g. Finder's desktop icon window).
nonisolated struct RecordingCaptureFilterSelection: Equatable, Sendable {
    let excludedApplicationProcessIDs: [pid_t]
    let exceptedWindowIDs: [CGWindowID]
    let excludesOwnApplication: Bool
}
