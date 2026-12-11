import AVFoundation
import CoreGraphics
import Foundation

/// What a click or drag visibly did on screen, read offline from tiny frames of the master (#129).
///
/// `ZoomPlanner` uses it to hold until the UI settles, frame a local change, zoom out on a
/// full-screen change, and not open a zoom for a click that changed nothing.
nonisolated struct ZoomActionOutcome: Equatable, Sendable {
    nonisolated enum Kind: Equatable, Sendable {
        case noChange
        /// Change near the click (popover, menu, field).
        case local
        /// Change away from the click (a result elsewhere on screen).
        case remote
        /// Most of the frame changed (navigation, new window, app switch).
        case fullScreen
    }

    /// `mouseDown` time of the action; the planner matches outcomes to clicks and drags by it.
    let time: Double
    let kind: Kind
    /// Bounding box of the changed cells (normalized, top-left origin); `nil` for `.noChange`.
    let changedRect: CameraRect?
    /// When the screen stopped changing after the action; the release when it changed at once or never
    /// settled within the sampled frames (continuous motion such as a video or spinner).
    let settleTime: Double
    /// Cells over `cellChangeThreshold` anywhere in the frame; the planner only drops a click when this is 0.
    let changedCells: Int

    static let gridWidth = 64
    static let gridHeight = 36
    /// Luminance difference (0...1) that counts a grid cell as changed.
    static let cellChangeThreshold: Float = 0.08
    /// Up to this fraction of changed cells is noise (caret blink, hover, baked cursor).
    static let noChangeMaxFraction = 0.005
    static let fullScreenMinFraction = 0.5
    /// A changed box this close to the click (normalized) is a local change.
    static let localMaxDistance = 0.12
    /// Cells around the click checked with the finer threshold: a toggle or a small button fills only
    /// part of one cell, so its change is diluted below `cellChangeThreshold` and the noise floor.
    static let nearClickRadiusCells = 2
    static let nearClickChangeThreshold: Float = 0.025
    /// "No change" is only trusted when the frames reach this long after release (popovers take a moment).
    static let noChangeMinObservedSeconds = 0.4
    /// Frame offsets after `mouseUp`; the "before" frame is taken just before `mouseDown`.
    static let afterOffsets: [Double] = [0.15, 0.4, 0.8, 1.4]
    static let beforeOffset = 0.05
    /// Fixed decode budget per recording; beyond it actions are sampled evenly.
    static let maxFrames = 240

    /// One sampled mouse action: press, release and where it was pressed.
    struct Action: Equatable, Sendable {
        let down: Double
        let up: Double
        let focus: ZoomFocusPoint
    }

    // MARK: - Pure classification

    /// Classifies one action from luminance grids (`gridWidth × gridHeight`, row-major, 0...1).
    /// `after` must be in time order; the last frame is the outcome, the first one matching it the settle.
    /// `nil` when nothing changed but the frames stop too soon after release to call it "no change".
    static func classify(
        action: Action,
        before: [Float],
        after: [(t: Double, grid: [Float])],
        gridWidth: Int = gridWidth,
        gridHeight: Int = gridHeight
    ) -> ZoomActionOutcome? {
        guard let final = after.last?.grid else { return nil }
        let total = gridWidth * gridHeight
        let noiseCells = Int(Double(total) * noChangeMaxFraction)
        var box = CellBox()
        var count = 0
        for row in 0..<gridHeight {
            for col in 0..<gridWidth where abs(final[row * gridWidth + col] - before[row * gridWidth + col]) > cellChangeThreshold {
                count += 1
                box.add(col, row)
            }
        }
        var nearBox = CellBox()
        let clickCol = min(gridWidth - 1, Int(action.focus.x * Double(gridWidth)))
        let clickRow = min(gridHeight - 1, Int(action.focus.y * Double(gridHeight)))
        for row in max(0, clickRow - nearClickRadiusCells)...min(gridHeight - 1, clickRow + nearClickRadiusCells) {
            for col in max(0, clickCol - nearClickRadiusCells)...min(gridWidth - 1, clickCol + nearClickRadiusCells)
            where abs(final[row * gridWidth + col] - before[row * gridWidth + col]) > nearClickChangeThreshold {
                nearBox.add(col, row)
            }
        }
        // Settled at the first frame that already looks like the final one (the first frame means "at
        // release"); a change only the last frame matches never settled, so it earns no extra hold.
        let settleIndex = after.firstIndex { changedCells($0.grid, final) <= noiseCells } ?? after.count - 1
        let settleTime = settleIndex == 0 || settleIndex == after.count - 1 ? action.up : after[settleIndex].t

        func rect(_ b: CellBox) -> CameraRect {
            CameraRect(
                x: Double(b.minX) / Double(gridWidth),
                y: Double(b.minY) / Double(gridHeight),
                width: Double(b.maxX - b.minX + 1) / Double(gridWidth),
                height: Double(b.maxY - b.minY + 1) / Double(gridHeight)
            )
        }
        guard count > noiseCells else {
            if !nearBox.isEmpty {
                return ZoomActionOutcome(time: action.down, kind: .local, changedRect: rect(nearBox), settleTime: settleTime, changedCells: count)
            }
            guard after[after.count - 1].t >= action.up + noChangeMinObservedSeconds - 1e-6 else { return nil }
            return ZoomActionOutcome(time: action.down, kind: .noChange, changedRect: nil, settleTime: settleTime, changedCells: count)
        }
        let changed = rect(box)
        let kind: Kind
        if Double(count) >= Double(total) * fullScreenMinFraction {
            kind = .fullScreen
        } else {
            let dx = max(changed.x - action.focus.x, 0, action.focus.x - (changed.x + changed.width))
            let dy = max(changed.y - action.focus.y, 0, action.focus.y - (changed.y + changed.height))
            kind = hypot(dx, dy) <= localMaxDistance ? .local : .remote
        }
        return ZoomActionOutcome(time: action.down, kind: kind, changedRect: changed, settleTime: settleTime, changedCells: count)
    }

    private struct CellBox {
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        var isEmpty: Bool { maxX < 0 }
        mutating func add(_ col: Int, _ row: Int) {
            minX = min(minX, col); maxX = max(maxX, col)
            minY = min(minY, row); maxY = max(maxY, row)
        }
    }

    private static func changedCells(_ a: [Float], _ b: [Float]) -> Int {
        zip(a, b).reduce(0) { $0 + (abs($1.0 - $1.1) > cellChangeThreshold ? 1 : 0) }
    }

    /// Mouse press/release pairs (clicks and drags) inside the frame, in time order.
    static func actions(in log: RecordingEventLog) -> [Action] {
        let width = Double(log.video.width), height = Double(log.video.height)
        var downs: [RecordingEventLog.MouseButton: (t: Double, focus: ZoomFocusPoint)] = [:]
        var result: [Action] = []
        for event in log.events.sorted(by: { $0.timestamp < $1.timestamp }) {
            switch event {
            case let .mouseDown(t, x, y, button, _, inside):
                guard inside, x.isFinite, y.isFinite, t.isFinite else { continue }
                downs[button] = (t, ZoomFocusPoint(pixelX: x, pixelY: y, videoWidth: width, videoHeight: height))
            case let .mouseUp(t, _, _, button, _):
                if let down = downs.removeValue(forKey: button) {
                    result.append(Action(down: down.t, up: max(down.t, t), focus: down.focus))
                }
            default:
                continue
            }
        }
        return result.sorted { $0.down < $1.down }
    }

    /// Frame times for each action within the budget: the "before" time, then after-offsets that stay
    /// before the next press (its own change would leak in). Actions with no after-frame are skipped.
    static func samplePlan(actions: [Action], duration: Double) -> [(action: Action, before: Double, after: [Double])] {
        let lastFrame = max(0.0, duration - 0.02)
        var plan: [(action: Action, before: Double, after: [Double])] = []
        for (index, action) in actions.enumerated() {
            let nextDown = index + 1 < actions.count ? actions[index + 1].down : .infinity
            let after = afterOffsets.map { action.up + $0 }.filter { $0 < nextDown - 0.02 && $0 <= lastFrame }
            guard !after.isEmpty, action.down <= lastFrame else { continue }
            plan.append((action, max(0.0, action.down - beforeOffset), after))
        }
        let perAction = 1 + afterOffsets.count
        guard plan.count * perAction > maxFrames else { return plan }
        // ponytail: even thinning past the budget; rank actions by importance if long recordings need it.
        let keep = maxFrames / perAction
        return (0..<keep).map { plan[$0 * plan.count / keep] }
    }

    // MARK: - Analysis of a recorded master

    /// Samples `gridWidth × gridHeight` luminance frames around every click and drag of `log` and
    /// classifies them. `nil` on a missing/unreadable master or when cancelled, so callers never cache
    /// a partial result; `[]` when there is nothing to analyze. Memory only.
    static func analyze(videoURL: URL, log: RecordingEventLog) async -> [ZoomActionOutcome]? {
        let plan = samplePlan(actions: actions(in: log), duration: log.video.duration)
        guard !plan.isEmpty else { return [] }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: videoURL))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: gridWidth, height: gridHeight)
        let tolerance = CMTime(value: 1, timescale: 30)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        func key(_ seconds: Double) -> Int { Int((seconds * 1000).rounded()) }
        let keys = Set(plan.flatMap { [key($0.before)] + $0.after.map(key) }).sorted()
        var grids: [Int: [Float]] = [:]
        for await result in generator.images(for: keys.map { CMTime(value: CMTimeValue($0), timescale: 1000) }) {
            if Task.isCancelled { return nil }
            guard let image = try? result.image, let grid = luminanceGrid(image) else { continue }
            grids[key(result.requestedTime.seconds)] = grid
        }
        if Task.isCancelled || grids.isEmpty { return nil }

        return plan.compactMap { item in
            guard let before = grids[key(item.before)] else { return nil }
            let after = item.after.compactMap { t in grids[key(t)].map { (t: t, grid: $0) } }
            guard !after.isEmpty else { return nil }
            return classify(action: item.action, before: before, after: after)
        }
    }

    /// Draws `image` into a `gridWidth × gridHeight` 8-bit gray buffer and returns it as 0...1 floats.
    static func luminanceGrid(_ image: CGImage) -> [Float]? {
        var bytes = [UInt8](repeating: 0, count: gridWidth * gridHeight)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: gridWidth,
                height: gridHeight,
                bitsPerComponent: 8,
                bytesPerRow: gridWidth,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: gridWidth, height: gridHeight))
            return true
        }
        // CGContext rows run top-down in memory, matching the top-left grid origin.
        return drawn ? bytes.map { Float($0) / 255 } : nil
    }
}
