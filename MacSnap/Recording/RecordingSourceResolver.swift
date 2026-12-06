import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

enum RecordingSourceError: LocalizedError {
    case noDisplayAvailable
    case emptyAreaSelection
    case windowNoLongerAvailable

    var errorDescription: String? {
        switch self {
        case .noDisplayAvailable:
            "No active display was found to record."
        case .emptyAreaSelection:
            "The selected recording area was too small."
        case .windowNoLongerAvailable:
            "The selected window is no longer available to record."
        }
    }
}

/// Resolves displays, windows, and area selections into `RecordingSourceTarget` values
/// with consistent AppKit ↔ CoreGraphics coordinate geometry.
enum RecordingSourceResolver {
    private static let minimumWindowDimension = 40.0

    static func primaryDisplayHeight() -> Double {
        let primary = NSScreen.screens.first { screen in
            abs(screen.frame.origin.x) < 0.5 && abs(screen.frame.origin.y) < 0.5
        } ?? NSScreen.screens.first
        return Double(primary?.frame.height ?? 0)
    }

    static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(number.uint32Value)
    }

    static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { self.displayID(for: $0) == displayID }
    }

    static func screenContainingMouse() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouseLocation) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    static func scaleFactor(for displayID: CGDirectDisplayID) -> Double {
        Double(screen(for: displayID)?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
    }

    /// Lists visible, normal-layer windows (excluding MacSnap's own windows) in front-to-back order.
    static func selectableWindows() async throws -> [SCWindow] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let ownPID = ProcessInfo.processInfo.processIdentifier

        return content.windows.filter { window in
            guard window.isOnScreen,
                  window.windowLayer == 0,
                  window.frame.width >= minimumWindowDimension,
                  window.frame.height >= minimumWindowDimension else {
                return false
            }
            if let app = window.owningApplication, app.processID == ownPID {
                return false
            }
            return true
        }
    }

    /// Resolves a full-display target for the display currently under the cursor.
    static func resolveScreenTarget() async throws -> RecordingSourceTarget {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let preferredDisplayID = screenContainingMouse().flatMap { displayID(for: $0) }
        guard let display = content.displays.first(where: { $0.displayID == preferredDisplayID })
            ?? content.displays.first else {
            throw RecordingSourceError.noDisplayAvailable
        }

        let excludedApps = await ownApplications(in: content)
        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
        let scale = scaleFactor(for: display.displayID)
        let (width, height) = RecordingCoordinateMapper.evenPixelDimensions(
            forPointSize: display.frame.size,
            scaleFactor: scale
        )
        let primaryHeight = primaryDisplayHeight()
        let geometry = RecordingEventLog.SourceGeometrySnapshot(
            t: 0,
            sourceRect: RecordingEventLog.EventRect(display.frame),
            displayBounds: RecordingEventLog.EventRect(display.frame),
            scaleFactor: scale
        )
        let metadata = RecordingEventLog.SourceMetadata(
            mode: .screen,
            displayID: display.displayID,
            windowID: nil,
            windowTitle: nil,
            applicationName: nil,
            initialGeometry: geometry
        )
        let overlayRect = RecordingCoordinateMapper.appKitRect(
            fromCGRect: display.frame,
            primaryDisplayHeight: primaryHeight
        )

        return RecordingSourceTarget(
            mode: .screen,
            filter: filter,
            sourceMetadata: metadata,
            streamSourceRect: nil,
            videoWidth: width,
            videoHeight: height,
            scaleFactor: scale,
            primaryDisplayHeight: primaryHeight,
            initialSourceFrameCG: display.frame,
            displayBoundsCG: display.frame,
            overlayAnchorRectAppKit: overlayRect,
            trackedWindowID: nil,
            excludesOwnApplication: !excludedApps.isEmpty
        )
    }

    /// Resolves a cropped area target on `screen` from an AppKit global selection rectangle.
    static func resolveAreaTarget(areaAppKit: CGRect, on screen: NSScreen) async throws -> RecordingSourceTarget {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let targetDisplayID = displayID(for: screen)
        guard let display = content.displays.first(where: { $0.displayID == targetDisplayID })
            ?? content.displays.first else {
            throw RecordingSourceError.noDisplayAvailable
        }

        let primaryHeight = primaryDisplayHeight()
        let areaCG = RecordingCoordinateMapper.cgRect(fromAppKitRect: areaAppKit, primaryDisplayHeight: primaryHeight)
        let localSourceRect = RecordingCoordinateMapper.displayLocalSourceRect(
            forAreaCG: areaCG,
            inDisplayFrameCG: display.frame
        )
        guard localSourceRect.width >= 8, localSourceRect.height >= 8 else {
            throw RecordingSourceError.emptyAreaSelection
        }

        let clampedAreaCG = CGRect(
            x: display.frame.origin.x + localSourceRect.origin.x,
            y: display.frame.origin.y + localSourceRect.origin.y,
            width: localSourceRect.width,
            height: localSourceRect.height
        )
        let excludedApps = await ownApplications(in: content)
        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
        let scale = Double(screen.backingScaleFactor)
        let (width, height) = RecordingCoordinateMapper.evenPixelDimensions(
            forPointSize: localSourceRect.size,
            scaleFactor: scale
        )
        let geometry = RecordingEventLog.SourceGeometrySnapshot(
            t: 0,
            sourceRect: RecordingEventLog.EventRect(clampedAreaCG),
            displayBounds: RecordingEventLog.EventRect(display.frame),
            scaleFactor: scale
        )
        let metadata = RecordingEventLog.SourceMetadata(
            mode: .area,
            displayID: display.displayID,
            windowID: nil,
            windowTitle: nil,
            applicationName: nil,
            initialGeometry: geometry
        )

        return RecordingSourceTarget(
            mode: .area,
            filter: filter,
            sourceMetadata: metadata,
            streamSourceRect: localSourceRect,
            videoWidth: width,
            videoHeight: height,
            scaleFactor: scale,
            primaryDisplayHeight: primaryHeight,
            initialSourceFrameCG: clampedAreaCG,
            displayBoundsCG: display.frame,
            overlayAnchorRectAppKit: areaAppKit.standardized,
            trackedWindowID: nil,
            excludesOwnApplication: !excludedApps.isEmpty
        )
    }

    /// Resolves a single-window target from a `CGWindowID`.
    static func resolveWindowTarget(windowID: CGWindowID) async throws -> RecordingSourceTarget {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let freshWindow = content.windows.first(where: { $0.windowID == windowID }) else {
            throw RecordingSourceError.windowNoLongerAvailable
        }

        let containingDisplay = display(containing: freshWindow.frame, in: content.displays)
        let displayID = containingDisplay?.displayID ?? CGMainDisplayID()
        let displayBounds = containingDisplay?.frame ?? CGDisplayBounds(displayID)
        let scale = scaleFactor(for: displayID)
        let (width, height) = RecordingCoordinateMapper.evenPixelDimensions(
            forPointSize: freshWindow.frame.size,
            scaleFactor: scale
        )
        let primaryHeight = primaryDisplayHeight()
        let geometry = RecordingEventLog.SourceGeometrySnapshot(
            t: 0,
            sourceRect: RecordingEventLog.EventRect(freshWindow.frame),
            displayBounds: RecordingEventLog.EventRect(displayBounds),
            scaleFactor: scale
        )
        let cleanedTitle = freshWindow.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (cleanedTitle?.isEmpty == false) ? cleanedTitle : nil
        let metadata = RecordingEventLog.SourceMetadata(
            mode: .window,
            displayID: displayID,
            windowID: freshWindow.windowID,
            windowTitle: title,
            applicationName: freshWindow.owningApplication?.applicationName,
            initialGeometry: geometry
        )
        let overlayRect = RecordingCoordinateMapper.appKitRect(
            fromCGRect: freshWindow.frame,
            primaryDisplayHeight: primaryHeight
        )

        return RecordingSourceTarget(
            mode: .window,
            filter: SCContentFilter(desktopIndependentWindow: freshWindow),
            sourceMetadata: metadata,
            streamSourceRect: nil,
            videoWidth: width,
            videoHeight: height,
            scaleFactor: scale,
            primaryDisplayHeight: primaryHeight,
            initialSourceFrameCG: freshWindow.frame,
            displayBoundsCG: displayBounds,
            overlayAnchorRectAppKit: overlayRect,
            trackedWindowID: freshWindow.windowID
        )
    }

    /// Reads the live CoreGraphics bounds of `windowID` so cursor mapping tracks window moves during recording.
    static func liveWindowFrameCG(windowID: CGWindowID) -> CGRect? {
        guard let infoList = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let info = infoList.first,
              let boundsDict = info[kCGWindowBounds as String] as? NSDictionary else {
            return nil
        }
        return CGRect(dictionaryRepresentation: boundsDict)
    }

    /// MacSnap's own app entry for `excludingApplications`, so its HUD and cards never appear in the video.
    /// Falls back to off-screen content because a menu bar app can have no on-screen window at this moment.
    private static func ownApplications(in content: SCShareableContent) async -> [SCRunningApplication] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let onScreen = content.applications.filter { $0.processID == ownPID }
        if !onScreen.isEmpty {
            return onScreen
        }
        let allContent = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return allContent?.applications.filter { $0.processID == ownPID } ?? []
    }

    private static func display(containing frameCG: CGRect, in displays: [SCDisplay]) -> SCDisplay? {
        let center = CGPoint(x: frameCG.midX, y: frameCG.midY)
        if let match = displays.first(where: { $0.frame.contains(center) }) {
            return match
        }
        return displays.max { lhs, rhs in
            let lhsArea = lhs.frame.intersection(frameCG).area
            let rhsArea = rhs.frame.intersection(frameCG).area
            return lhsArea < rhsArea
        }
    }
}

private extension CGRect {
    var area: Double {
        guard !isNull, !isEmpty else { return 0 }
        return Double(width) * Double(height)
    }
}
