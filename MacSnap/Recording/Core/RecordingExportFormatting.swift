import CoreGraphics
import Foundation

/// Locale-safe string formatting for the Recording Editor export sheet.
///
/// Pixel dimensions, width presets, and frame rates are formatted as plain ASCII digits
/// without locale grouping separators (so `2640×1160` never renders as `2.640×1.160` in
/// locales such as `id_ID` or `de_DE`).
nonisolated enum RecordingExportFormatting {
    /// Formats pixel dimensions as `<width>×<height>` with no grouping separators.
    static func dimensions(for size: CGSize) -> String {
        let width = size.width.isFinite ? max(0, Int(size.width.rounded())) : 0
        let height = size.height.isFinite ? max(0, Int(size.height.rounded())) : 0
        return "\(width)×\(height)"
    }

    /// Formats a GIF width preset label (e.g. `"1080 px"`) with no grouping separators.
    static func pixelWidth(_ width: Int) -> String {
        "\(max(0, width)) px"
    }

    /// Formats a frame rate label (e.g. `"12 fps"`) with no grouping separators.
    static func frameRate(_ fps: Int) -> String {
        "\(max(0, fps)) fps"
    }

    /// Formats an approximate output file size (e.g. `"About 29.6 MB"`), or `"—"` when unavailable.
    static func estimatedFileSize(bytes: Int64, locale: Locale = .current) -> String {
        guard bytes > 0 else { return "—" }
        let formatted = ByteCountFormatStyle(style: .file)
            .locale(locale)
            .format(bytes)
        return "About \(formatted)"
    }

    /// Formats the GIF maximum-duration cap notice without locale grouping on the numbers.
    static func gifDurationLimitMessage(maxSeconds: Double, fps: Int) -> String {
        let seconds = maxSeconds.isFinite ? max(0, Int(maxSeconds.rounded(.down))) : 0
        let clampedFPS = max(0, fps)
        return "Clip exceeds the \(seconds) s maximum for GIF export at \(clampedFPS) fps. Trim the clip shorter or lower the frame rate."
    }
}
