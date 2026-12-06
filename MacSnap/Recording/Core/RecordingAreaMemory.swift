import CoreGraphics
import Foundation

/// Remembers the last confirmed recording area per display (stored as display-local AppKit points).
nonisolated enum RecordingAreaMemory {
    private static let keyPrefix = "recordingLastArea."

    static func key(for displayID: CGDirectDisplayID) -> String {
        keyPrefix + String(displayID)
    }

    static func save(
        _ localRect: CGRect,
        for displayID: CGDirectDisplayID,
        in defaults: UserDefaults = .standard
    ) {
        let standardized = localRect.standardized
        guard standardized.width >= RecordingAreaGeometry.minimumSize,
              standardized.height >= RecordingAreaGeometry.minimumSize else {
            return
        }
        let values: [Double] = [
            Double(standardized.origin.x),
            Double(standardized.origin.y),
            Double(standardized.width),
            Double(standardized.height),
        ]
        defaults.set(values, forKey: key(for: displayID))
    }

    static func load(
        for displayID: CGDirectDisplayID,
        clampedTo bounds: CGRect,
        in defaults: UserDefaults = .standard
    ) -> CGRect? {
        guard let values = defaults.array(forKey: key(for: displayID)) as? [Double],
              values.count == 4,
              values.allSatisfy(\.isFinite),
              values[2] >= RecordingAreaGeometry.minimumSize,
              values[3] >= RecordingAreaGeometry.minimumSize else {
            return nil
        }
        let raw = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        let clamped = RecordingAreaGeometry.clamp(raw, to: bounds)
        guard clamped.width >= RecordingAreaGeometry.minimumSize,
              clamped.height >= RecordingAreaGeometry.minimumSize else {
            return nil
        }
        return clamped
    }

    static func hasSavedArea(
        for displayID: CGDirectDisplayID,
        in defaults: UserDefaults = .standard
    ) -> Bool {
        guard let values = defaults.array(forKey: key(for: displayID)) as? [Double],
              values.count == 4,
              values.allSatisfy(\.isFinite) else {
            return false
        }
        return values[2] >= RecordingAreaGeometry.minimumSize && values[3] >= RecordingAreaGeometry.minimumSize
    }
}
