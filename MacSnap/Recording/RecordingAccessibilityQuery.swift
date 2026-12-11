import ApplicationServices
import CoreGraphics

/// Live Accessibility reads for element-aware framing (#130). Only geometry and the role (mapped at once onto
/// `RecordingEventLog.ElementRole`) are read: never titles, values, labels or text. Blocking: call off the
/// main thread (`RecordingAccessibilitySampler`). Each element gets a short messaging timeout, so a hung app
/// costs at most a few `messagingTimeout`s per read.
nonisolated enum RecordingAccessibilityQuery {
    static let messagingTimeout: Float = 0.1

    static let live = RecordingAccessibilitySampler.Queries(
        element: { elementFrame(atCG: $0) },
        caret: { focusedCaretBounds() }
    )

    static func elementFrame(atCG point: CGPoint) -> (frame: CGRect, role: RecordingEventLog.ElementRole)? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, messagingTimeout)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
              let element = hit else { return nil }
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        guard let position = axValue(element, kAXPositionAttribute),
              let size = axValue(element, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(size, .cgSize, &extent) else { return nil }
        return (CGRect(origin: origin, size: extent), RecordingEventLog.ElementRole(axRole: role(element, kAXRoleAttribute)))
    }

    static func focusedCaretBounds() -> CGRect? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, messagingTimeout)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else { return nil }
        let focused = focusedRef as! AXUIElement
        AXUIElementSetMessagingTimeout(focused, messagingTimeout)
        // Never sample password fields: the caret position would hint at the secret's length.
        guard role(focused, kAXSubroleAttribute) != kAXSecureTextFieldSubrole,
              let rangeValue = axValue(focused, kAXSelectedTextRangeAttribute) else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rangeValue, .cfRange, &range) else { return nil }
        if let rect = bounds(focused, range), rect.height > 0 {
            return rect
        }
        // A collapsed caret often has no bounds of its own: use the trailing edge of the character before it.
        guard range.length == 0, range.location > 0,
              let previous = bounds(focused, CFRange(location: range.location - 1, length: 1)),
              previous.height > 0 else { return nil }
        return CGRect(x: previous.maxX, y: previous.minY, width: 0, height: previous.height)
    }

    private static func bounds(_ element: AXUIElement, _ range: CFRange) -> CGRect? {
        var range = range
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXBoundsForRangeParameterizedAttribute as CFString, parameter, &value
        ) == .success, let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(value as! AXValue, .cgRect, &rect) else { return nil }
        return rect
    }

    private static func axValue(_ element: AXUIElement, _ attribute: String) -> AXValue? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue)
    }

    /// Role or subrole only: a system identifier such as `"AXButton"`, never user-visible text.
    private static func role(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }
}
