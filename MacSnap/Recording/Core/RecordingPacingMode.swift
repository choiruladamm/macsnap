import Foundation

/// How a recording's idle ranges are retimed on export.
nonisolated enum RecordingPacingMode: Codable, Equatable, Hashable, Sendable {
    static let defaultSpeedUpFactor = 4.0
    static let maxSpeedUpFactor = 64.0

    case off
    case speedUp(factor: Double)
    case cut

    /// Speed-up factors are clamped to `1...maxSpeedUpFactor`; non-finite falls back to the default.
    var sanitized: RecordingPacingMode {
        guard case let .speedUp(factor) = self else { return self }
        let safe = factor.isFinite ? min(max(factor, 1.0), Self.maxSpeedUpFactor) : Self.defaultSpeedUpFactor
        return .speedUp(factor: safe)
    }
}
