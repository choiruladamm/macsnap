import CoreGraphics
import Foundation

/// Pure layout math for the area-mode recording border overlay.
///
/// Positions a borderless panel slightly outside the recorded area (clamped to the display frame)
/// and computes the interior cutout rect in panel-local coordinates so all glow and stroke drawing
/// stays strictly outside the recorded area.
nonisolated enum RecordingAreaBorderGeometry {
    static let defaultOutset = 14.0

    /// Global AppKit frame for the border panel, outset around `areaAppKit` and clamped to `displayFrame`.
    static func panelFrame(
        forAreaAppKit areaAppKit: CGRect,
        inDisplayFrame displayFrame: CGRect,
        outset: Double = defaultOutset
    ) -> CGRect {
        let area = areaAppKit.standardized
        let bounds = displayFrame.standardized
        let expanded = area.insetBy(dx: -outset, dy: -outset)
        guard !bounds.isNull, !bounds.isEmpty else {
            return expanded
        }
        let clamped = expanded.intersection(bounds)
        return clamped.isNull ? area : clamped
    }

    /// Recorded area converted into `panelFrame`'s local AppKit coordinate space (origin at bottom-left).
    static func cutoutRect(forAreaAppKit areaAppKit: CGRect, inPanelFrame panelFrame: CGRect) -> CGRect {
        let area = areaAppKit.standardized
        let panel = panelFrame.standardized
        return CGRect(
            x: area.minX - panel.minX,
            y: area.minY - panel.minY,
            width: area.width,
            height: area.height
        )
    }

    /// Recorded area converted into `panelFrame`'s local SwiftUI coordinate space (origin at top-left).
    static func swiftUICutoutRect(forAreaAppKit areaAppKit: CGRect, inPanelFrame panelFrame: CGRect) -> CGRect {
        let appKitCutout = cutoutRect(forAreaAppKit: areaAppKit, inPanelFrame: panelFrame)
        let panelHeight = panelFrame.standardized.height
        return CGRect(
            x: appKitCutout.minX,
            y: panelHeight - appKitCutout.maxY,
            width: appKitCutout.width,
            height: appKitCutout.height
        )
    }
}
