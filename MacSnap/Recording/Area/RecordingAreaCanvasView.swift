import AppKit
import SwiftUI

/// Full-display interactive canvas for creating, moving, and resizing a recording area selection.
///
/// Draws a ~45 % outer dim with a soft edge vignette, crisp bordered cutout with drop shadow,
/// and 8 circular resize handles, while hosting native SwiftUI views for the live pixel size pill
/// and the inline action bar.
final class RecordingAreaCanvasView: NSView {
    private enum InteractionMode {
        case none
        case creating(origin: CGPoint)
        case moving(startPoint: CGPoint, initialRect: CGRect)
        case resizing(handle: RecordingAreaResizeHandle, initialRect: CGRect)
    }

    private static let handleDiameter = 10.0
    private static let handleHitRadius = 11.0

    let model: RecordingAreaOverlayModel
    private let scaleFactor: Double
    private let showsHint: Bool
    /// The screen's `visibleFrame` in canvas coordinates: the size pill stays out of the menu bar and Dock.
    private let visibleBounds: CGRect?
    private let onBeginInteraction: () -> Void
    private let onUseLastAreaRequest: () -> CGRect?
    private let onConfirm: (CGRect) -> Void
    private let onCancel: () -> Void

    private(set) var selectionRect: CGRect?
    private var interaction: InteractionMode = .none
    private var hoveredHandle: RecordingAreaResizeHandle?
    private var isHoveringSelection = false
    private var forceMaterialForOffscreen: Bool

    private var sizePillHost: NSHostingView<AnyView>?
    private var inlineBarHost: NSHostingView<AnyView>?
    private var initialPromptHost: NSHostingView<AnyView>?

    init(
        frame: CGRect,
        scaleFactor: Double,
        showsHint: Bool,
        hasLastArea: Bool,
        visibleBounds: CGRect? = nil,
        initialSelection: CGRect? = nil,
        forceMaterialForOffscreen: Bool = false,
        onBeginInteraction: @escaping () -> Void = {},
        onUseLastAreaRequest: @escaping () -> CGRect? = { nil },
        onConfirm: @escaping (CGRect) -> Void = { _ in },
        onCancel: @escaping () -> Void = {}
    ) {
        self.model = RecordingAreaOverlayModel(hasLastArea: hasLastArea)
        self.scaleFactor = max(1.0, scaleFactor)
        self.showsHint = showsHint
        self.visibleBounds = visibleBounds
        self.forceMaterialForOffscreen = forceMaterialForOffscreen
        self.onBeginInteraction = onBeginInteraction
        self.onUseLastAreaRequest = onUseLastAreaRequest
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        super.init(frame: frame)

        setupHostedControls()
        if let initialSelection {
            setSelection(RecordingAreaGeometry.clamp(initialSelection, to: bounds))
        } else {
            syncHostedControls()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        positionHostedControls()
    }

    var isEditingSizeField: Bool {
        model.isEditingSize || (window?.firstResponder is NSTextView)
    }

    var hasSelection: Bool {
        guard let selectionRect else { return false }
        return selectionRect.width >= RecordingAreaGeometry.minimumSize
            && selectionRect.height >= RecordingAreaGeometry.minimumSize
    }

    func setSelection(_ rect: CGRect?) {
        selectionRect = rect
        if let rect {
            let (w, h) = RecordingAreaGeometry.evenPixelDimensions(for: rect, scaleFactor: scaleFactor)
            model.updatePixelSize(width: w, height: h)
        }
        syncHostedControls()
        needsDisplay = true
    }

    func clearSelection() {
        interaction = .none
        hoveredHandle = nil
        isHoveringSelection = false
        selectionRect = nil
        model.isEditingSize = false
        syncHostedControls()
        needsDisplay = true
    }

    func cancelSizeFieldEditing() {
        model.restoreFormattedSizeText()
        window?.makeFirstResponder(self)
    }

    func nudgeSelection(dx: Double, dy: Double) {
        guard let selectionRect else { return }
        let nudged = RecordingAreaGeometry.nudge(selectionRect, dx: dx, dy: dy, in: bounds)
        setSelection(nudged)
    }

    func confirmCurrentSelection() {
        guard let selectionRect,
              selectionRect.width >= RecordingAreaGeometry.minimumSize,
              selectionRect.height >= RecordingAreaGeometry.minimumSize else {
            return
        }
        onConfirm(selectionRect)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        updateHoverAndCursor(at: local)
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel()
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        onBeginInteraction()

        // Clicking outside the inline bar exits text editing without swallowing the drag.
        if isEditingSizeField {
            commitSizeInput(model.sizeText)
            window?.makeFirstResponder(self)
        }

        if let current = selectionRect {
            if let handle = RecordingAreaGeometry.hitTestHandle(at: local, selection: current, hitRadius: Self.handleHitRadius) {
                interaction = .resizing(handle: handle, initialRect: current)
                syncHostedControls()
                needsDisplay = true
                return
            }
            if current.contains(local) {
                if event.clickCount == 2 {
                    confirmCurrentSelection()
                    return
                }
                interaction = .moving(startPoint: local, initialRect: current)
                NSCursor.closedHand.set()
                syncHostedControls()
                needsDisplay = true
                return
            }
        }

        interaction = .creating(origin: local)
        selectionRect = CGRect(origin: local, size: .zero)
        syncHostedControls()
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        switch interaction {
        case .none:
            return
        case let .creating(origin):
            let next = RecordingAreaGeometry.rectFromDrag(
                origin: origin,
                current: local,
                aspectRatio: model.aspectPreset.ratio,
                in: bounds
            )
            setSelection(next)
        case let .moving(startPoint, initialRect):
            let delta = CGSize(width: local.x - startPoint.x, height: local.y - startPoint.y)
            let next = RecordingAreaGeometry.move(initialRect, by: delta, in: bounds)
            setSelection(next)
        case let .resizing(handle, initialRect):
            let next = RecordingAreaGeometry.resize(
                initialRect,
                handle: handle,
                to: local,
                aspectRatio: model.aspectPreset.ratio,
                in: bounds
            )
            setSelection(next)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let finishedMode = interaction
        interaction = .none
        if case .creating = finishedMode, !hasSelection {
            selectionRect = nil
        }
        syncHostedControls()
        needsDisplay = true
        let local = convert(event.locationInWindow, from: nil)
        updateHoverAndCursor(at: local)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast

        let activeSelection: CGRect? = if let rect = selectionRect, rect.width >= 2, rect.height >= 2 {
            rect
        } else {
            nil
        }

        // 1. ~45% outer dim + soft edge vignette (cut out around the selection).
        context.saveGState()
        let maskPath = CGMutablePath()
        maskPath.addRect(bounds)
        if let selection = activeSelection {
            maskPath.addRect(selection)
        }
        context.addPath(maskPath)
        context.clip(using: .evenOdd)

        let dimAlpha: CGFloat = reduceTransparency ? 0.56 : 0.45
        NSColor.black.withAlphaComponent(dimAlpha).setFill()
        bounds.fill()

        if !reduceTransparency {
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let outerRadius = hypot(Double(bounds.width), Double(bounds.height)) * 0.55
            let innerRadius = min(Double(bounds.width), Double(bounds.height)) * 0.28
            let colors = [
                NSColor.black.withAlphaComponent(0.0).cgColor,
                NSColor.black.withAlphaComponent(0.24).cgColor,
            ] as CFArray
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors,
                locations: [0.0, 1.0]
            ) {
                context.drawRadialGradient(
                    gradient,
                    startCenter: center,
                    startRadius: innerRadius,
                    endCenter: center,
                    endRadius: outerRadius,
                    options: [.drawsAfterEndLocation]
                )
            }
        }
        context.restoreGState()

        // 2. Crisp selection border with subtle outer shadow + dark hairline contrast edge.
        guard let selection = activeSelection else { return }

        context.saveGState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
        shadow.shadowBlurRadius = 10
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.set()

        let borderWidth: CGFloat = increaseContrast ? 2.2 : 1.5
        let borderRect = selection.insetBy(dx: borderWidth * 0.5, dy: borderWidth * 0.5)
        let borderPath = NSBezierPath(rect: borderRect)
        borderPath.lineWidth = borderWidth
        NSColor.white.withAlphaComponent(0.96).setStroke()
        borderPath.stroke()
        context.restoreGState()

        // Outer subtle hairline so the white border stays readable over pure-white windows.
        let hairlinePath = NSBezierPath(rect: selection.insetBy(dx: -0.5, dy: -0.5))
        hairlinePath.lineWidth = 0.75
        NSColor.black.withAlphaComponent(increaseContrast ? 0.65 : 0.35).setStroke()
        hairlinePath.stroke()

        // 3. Eight circular resize handles (shown whenever not mid-create).
        let isCreating: Bool = if case .creating = interaction { true } else { false }
        if !isCreating, hasSelection {
            for handle in RecordingAreaResizeHandle.allCases {
                drawHandle(handle, on: selection, increaseContrast: increaseContrast)
            }
        }
    }

    private func drawHandle(_ handle: RecordingAreaResizeHandle, on selection: CGRect, increaseContrast: Bool) {
        let center = handle.position(on: selection)
        let isHovered = hoveredHandle == handle
        let diameter = Self.handleDiameter + (isHovered ? 2.0 : 0.0)
        let rect = CGRect(
            x: Double(center.x) - diameter * 0.5,
            y: Double(center.y) - diameter * 0.5,
            width: diameter,
            height: diameter
        )

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.38)
        shadow.shadowBlurRadius = 4
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()

        let knob = NSBezierPath(ovalIn: rect)
        NSColor.white.setFill()
        knob.fill()
        NSGraphicsContext.restoreGraphicsState()

        knob.lineWidth = increaseContrast ? 1.5 : 1.0
        NSColor.black.withAlphaComponent(increaseContrast ? 0.7 : 0.35).setStroke()
        knob.stroke()
    }

    private func setupHostedControls() {
        let inlineBar = RecordingAreaInlineBarView(
            model: model,
            actions: RecordingAreaInlineBarView.Actions(
                onSelectAspect: { [weak self] preset in
                    self?.applyAspectPreset(preset)
                },
                onCommitSize: { [weak self] text in
                    self?.commitSizeInput(text)
                },
                onUseLastArea: { [weak self] in
                    self?.applyLastArea()
                },
                onCancel: { [weak self] in
                    self?.onCancel()
                },
                onRecord: { [weak self] in
                    self?.confirmCurrentSelection()
                }
            )
        )
        .environment(\.recordingSurfaceUsesMaterial, forceMaterialForOffscreen)

        let barHost = NSHostingView(rootView: AnyView(inlineBar))
        barHost.sizingOptions = [.intrinsicContentSize]
        barHost.translatesAutoresizingMaskIntoConstraints = true
        barHost.autoresizingMask = []
        barHost.isHidden = true
        addSubview(barHost)
        inlineBarHost = barHost

        let prompt = RecordingAreaInitialPromptView(
            hasLastArea: model.hasLastArea,
            onUseLastArea: { [weak self] in
                self?.onBeginInteraction()
                self?.applyLastArea()
            }
        )
        .environment(\.recordingSurfaceUsesMaterial, forceMaterialForOffscreen)

        let promptHost = NSHostingView(rootView: AnyView(prompt))
        promptHost.sizingOptions = [.intrinsicContentSize]
        promptHost.translatesAutoresizingMaskIntoConstraints = true
        promptHost.autoresizingMask = []
        addSubview(promptHost)
        initialPromptHost = promptHost

        let pillHost = NSHostingView(rootView: AnyView(
            RecordingAreaSizePillView(pixelWidth: model.pixelWidth, pixelHeight: model.pixelHeight)
                .environment(\.recordingSurfaceUsesMaterial, forceMaterialForOffscreen)
        ))
        pillHost.sizingOptions = [.intrinsicContentSize]
        pillHost.translatesAutoresizingMaskIntoConstraints = true
        pillHost.autoresizingMask = []
        pillHost.isHidden = true
        addSubview(pillHost)
        sizePillHost = pillHost
    }

    private func syncHostedControls() {
        let isDragging: Bool = switch interaction {
        case .none: false
        case .creating, .moving, .resizing: true
        }

        if let selection = selectionRect, selection.width >= 2, selection.height >= 2 {
            initialPromptHost?.isHidden = true

            if let sizePillHost {
                sizePillHost.rootView = AnyView(
                    RecordingAreaSizePillView(pixelWidth: model.pixelWidth, pixelHeight: model.pixelHeight)
                        .environment(\.recordingSurfaceUsesMaterial, forceMaterialForOffscreen)
                )
                sizePillHost.isHidden = false
            }

            if let inlineBarHost {
                inlineBarHost.isHidden = isDragging || !hasSelection
            }
        } else {
            sizePillHost?.isHidden = true
            inlineBarHost?.isHidden = true
            initialPromptHost?.isHidden = !showsHint
        }

        positionHostedControls()
    }

    private func positionHostedControls() {
        if let selection = selectionRect, selection.width >= 2, selection.height >= 2 {
            if let sizePillHost, !sizePillHost.isHidden {
                let pillSize = Self.measuredSize(of: sizePillHost)
                if pillSize.width > 0, pillSize.height > 0 {
                    let pillOrigin = RecordingAreaGeometry.sizePillOrigin(
                        pillSize: pillSize,
                        selection: selection,
                        in: visibleBounds.map { $0.intersection(bounds) } ?? bounds
                    )
                    let targetFrame = CGRect(origin: pillOrigin, size: pillSize)
                    if sizePillHost.frame != targetFrame {
                        sizePillHost.frame = targetFrame
                    }
                }
            }

            if let inlineBarHost, !inlineBarHost.isHidden {
                let barSize = Self.measuredSize(of: inlineBarHost)
                if barSize.width > 0, barSize.height > 0 {
                    let barOrigin = RecordingAreaGeometry.inlineBarOrigin(
                        barSize: barSize,
                        selection: selection,
                        in: bounds
                    )
                    let targetFrame = CGRect(origin: barOrigin, size: barSize)
                    if inlineBarHost.frame != targetFrame {
                        inlineBarHost.frame = targetFrame
                    }
                }
            }
        } else if let initialPromptHost, !initialPromptHost.isHidden {
            let size = Self.measuredSize(of: initialPromptHost)
            if size.width > 0, size.height > 0 {
                let x = (Double(bounds.midX) - Double(size.width) * 0.5).rounded()
                let y = max(24.0, (Double(bounds.maxY) - 88.0 - Double(size.height)).rounded())
                let targetFrame = CGRect(origin: CGPoint(x: x, y: y), size: size)
                if initialPromptHost.frame != targetFrame {
                    initialPromptHost.frame = targetFrame
                }
            }
        }
    }

    private static func measuredSize(of view: NSView) -> CGSize {
        let intrinsic = view.intrinsicContentSize
        if intrinsic.width > 0, intrinsic.height > 0 {
            return intrinsic
        }
        return view.fittingSize
    }

    private func applyAspectPreset(_ preset: RecordingAreaAspectPreset) {
        model.aspectPreset = preset
        guard let selectionRect, let ratio = preset.ratio else { return }
        let adjusted = RecordingAreaGeometry.applyAspectRatio(ratio, to: selectionRect, in: bounds)
        setSelection(adjusted)
    }

    private func commitSizeInput(_ text: String) {
        guard let selectionRect else { return }
        guard let parsed = RecordingAreaGeometry.parseSizeInput(text) else {
            model.restoreFormattedSizeText()
            return
        }
        if parsed.width == model.pixelWidth, parsed.height == model.pixelHeight {
            model.restoreFormattedSizeText()
            return
        }
        model.aspectPreset = .free
        let resized = RecordingAreaGeometry.applyPixelSize(
            width: parsed.width,
            height: parsed.height,
            to: selectionRect,
            scaleFactor: scaleFactor,
            in: bounds
        )
        model.isEditingSize = false
        setSelection(resized)
    }

    private func applyLastArea() {
        guard let restored = onUseLastAreaRequest() else { return }
        model.aspectPreset = .free
        setSelection(RecordingAreaGeometry.clamp(restored, to: bounds))
    }

    private func updateHoverAndCursor(at local: CGPoint) {
        if let bar = inlineBarHost, !bar.isHidden, bar.frame.contains(local) {
            hoveredHandle = nil
            isHoveringSelection = false
            NSCursor.arrow.set()
            return
        }
        if let prompt = initialPromptHost, !prompt.isHidden, prompt.frame.contains(local) {
            hoveredHandle = nil
            isHoveringSelection = false
            NSCursor.arrow.set()
            return
        }

        guard let current = selectionRect, hasSelection else {
            if hoveredHandle != nil || isHoveringSelection {
                hoveredHandle = nil
                isHoveringSelection = false
                needsDisplay = true
            }
            NSCursor.crosshair.set()
            return
        }

        let nextHandle = RecordingAreaGeometry.hitTestHandle(at: local, selection: current, hitRadius: Self.handleHitRadius)
        let nextInside = nextHandle == nil && current.contains(local)

        if nextHandle != hoveredHandle || nextInside != isHoveringSelection {
            hoveredHandle = nextHandle
            isHoveringSelection = nextInside
            needsDisplay = true
        }

        if let nextHandle {
            Self.cursor(for: nextHandle).set()
        } else if nextInside {
            NSCursor.openHand.set()
        } else {
            NSCursor.crosshair.set()
        }
    }

    private static func cursor(for handle: RecordingAreaResizeHandle) -> NSCursor {
        let position: NSCursor.FrameResizePosition = switch handle {
        case .topLeft: .topLeft
        case .top: .top
        case .topRight: .topRight
        case .right: .right
        case .bottomRight: .bottomRight
        case .bottom: .bottom
        case .bottomLeft: .bottomLeft
        case .left: .left
        }
        return NSCursor.frameResize(position: position, directions: .all)
    }
}
