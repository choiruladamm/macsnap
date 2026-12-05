import Foundation

/// Optional presentation frame (background, padding, corner radius, shadow) rendered around the video.
///
/// Off by default in F8b; `Codable` so F8c's style panel can edit and persist it directly.
nonisolated struct RecordingFrameStyle: Codable, Equatable, Sendable {
    nonisolated struct RGBAColor: Codable, Equatable, Sendable {
        var red: Double
        var green: Double
        var blue: Double
        var alpha: Double

        init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
            self.red = red
            self.green = green
            self.blue = blue
            self.alpha = alpha
        }
    }

    nonisolated enum Background: Codable, Equatable, Sendable {
        case gradient(topLeading: RGBAColor, bottomTrailing: RGBAColor)
        case solid(RGBAColor)

        static let systemSlate = Background.gradient(
            topLeading: RGBAColor(red: 0.14, green: 0.18, blue: 0.28),
            bottomTrailing: RGBAColor(red: 0.08, green: 0.10, blue: 0.16)
        )

        static let systemBlue = Background.gradient(
            topLeading: RGBAColor(red: 0.16, green: 0.42, blue: 0.88),
            bottomTrailing: RGBAColor(red: 0.10, green: 0.22, blue: 0.56)
        )
    }

    var isEnabled: Bool
    var background: Background
    /// Padding on each side as a fraction of output dimensions (`0.0...0.2`).
    var paddingFraction: Double
    /// Corner radius in logical points (scaled proportionally to output height relative to 1080p).
    var cornerRadius: Double
    /// Shadow blur radius in logical points (scaled proportionally to output height relative to 1080p).
    var shadowRadius: Double
    /// Shadow opacity (`0.0...1.0`).
    var shadowOpacity: Double

    static let none = RecordingFrameStyle(
        isEnabled: false,
        background: .systemSlate,
        paddingFraction: 0.06,
        cornerRadius: 18.0,
        shadowRadius: 24.0,
        shadowOpacity: 0.35
    )

    static let framedDefault = RecordingFrameStyle(
        isEnabled: true,
        background: .systemSlate,
        paddingFraction: 0.06,
        cornerRadius: 18.0,
        shadowRadius: 24.0,
        shadowOpacity: 0.35
    )
}
