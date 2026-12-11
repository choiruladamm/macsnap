import ApplicationServices
import CoreGraphics
import Darwin

/// Live Accessibility reads for element-aware framing (#130). Only geometry and the role (mapped at once onto
/// `RecordingEventLog.ElementRole`) are read: never titles, values, labels or text. Blocking: call off the
/// main thread (`RecordingAccessibilitySampler`). Each element gets a short messaging timeout, so a hung app
/// costs at most a few `messagingTimeout`s per read.
nonisolated enum RecordingAccessibilityQuery {
    static let messagingTimeout: Float = 0.1
    /// Caret heights outside this range (points) are bogus reads (window-relative or flipped bounds, whole views).
    static let caretHeightRange: ClosedRange<CGFloat> = 4...200

    static let live = RecordingAccessibilitySampler.Queries(
        element: { elementFrame(atCG: $0) },
        caret: { focusedCaretBounds() }
    )

    static func elementFrame(atCG point: CGPoint) -> (frame: CGRect, role: RecordingEventLog.ElementRole)? {
        let system = systemWide()
        guard var element = element(in: system, at: point) else { return nil }
        // MacSnap's own panels (area border, HUD) sit above the recorded app: hit-test the focused app instead.
        if pid(of: element) == getpid() {
            guard let app = copyElement(system, kAXFocusedApplicationAttribute), pid(of: app) != getpid(),
                  let underneath = self.element(in: app, at: point) else { return nil }
            element = underneath
        }
        guard let frame = frame(of: element) else { return nil }
        return (frame, RecordingEventLog.ElementRole(axRole: role(element, kAXRoleAttribute).value))
    }

    static func focusedCaretBounds() -> CGRect? {
        guard let focused = copyElement(systemWide(), kAXFocusedUIElementAttribute), pid(of: focused) != getpid() else { return nil }
        AXUIElementSetMessagingTimeout(focused, messagingTimeout)
        let subrole = role(focused, kAXSubroleAttribute)
        guard caretAllowed(subroleError: subrole.error, subrole: subrole.value),
              let rangeValue = axValue(focused, kAXSelectedTextRangeAttribute),
              let fieldFrame = frame(of: focused) else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rangeValue, .cfRange, &range) else { return nil }
        let caret: CGRect?
        if range.length > 0 {
            // A selection is framed at its trailing (insertion) edge, not its centre.
            caret = bounds(focused, CFRange(location: range.location + range.length - 1, length: 1)).map(trailingEdge)
        } else if let rect = bounds(focused, range), rect.height > 0 {
            caret = rect
        } else if range.location > 0 {
            // A collapsed caret often has no bounds of its own: use the trailing edge of the character before it.
            caret = bounds(focused, CFRange(location: range.location - 1, length: 1)).map(trailingEdge)
        } else {
            caret = nil
        }
        guard let caret, caretPlausible(caret, in: fieldFrame) else { return nil }
        return caret
    }

    /// Password fields are never sampled (the caret position hints at the secret's length). A subrole read that
    /// fails for any reason other than "no such attribute" fails closed.
    static func caretAllowed(subroleError: AXError, subrole: String?) -> Bool {
        switch subroleError {
        case .success: subrole != kAXSecureTextFieldSubrole
        case .noValue, .attributeUnsupported: true
        default: false
        }
    }

    /// The caret must sit inside its focused element (small slack) with a line-like height.
    static func caretPlausible(_ caret: CGRect, in field: CGRect) -> Bool {
        caretHeightRange.contains(caret.height) && field.insetBy(dx: -4, dy: -4).contains(CGPoint(x: caret.midX, y: caret.midY))
    }

    private static func trailingEdge(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.maxX, y: rect.minY, width: 0, height: rect.height)
    }

    /// Sets the messaging timeout on the system-wide element, which macOS applies process-wide to every AX call
    /// MacSnap makes (it makes none outside this feature).
    private static func systemWide() -> AXUIElement {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, messagingTimeout)
        return system
    }

    private static func element(in container: AXUIElement, at point: CGPoint) -> AXUIElement? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(container, Float(point.x), Float(point.y), &hit) == .success, let hit else { return nil }
        AXUIElementSetMessagingTimeout(hit, messagingTimeout)
        return hit
    }

    private static func pid(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let position = axValue(element, kAXPositionAttribute),
              let size = axValue(element, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(size, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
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

    private static func copyElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let result = value as! AXUIElement
        AXUIElementSetMessagingTimeout(result, messagingTimeout)
        return result
    }

    private static func axValue(_ element: AXUIElement, _ attribute: String) -> AXValue? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue)
    }

    /// Role or subrole only: a system identifier such as `"AXButton"`, never user-visible text.
    private static func role(_ element: AXUIElement, _ attribute: String) -> (error: AXError, value: String?) {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return (error, error == .success ? value as? String : nil)
    }
}
