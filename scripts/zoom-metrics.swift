// Zoom planner metrics over recorded event logs (issue #121).
// Build: swiftc -O -swift-version 5 -enable-bare-slash-regex -o /tmp/zoom-metrics MacSnap/Recording/Core/*.swift scripts/zoom-metrics.swift
// Run:   /tmp/zoom-metrics scripts/fixtures/zoom-dataset/*.events.json
import Foundation
import CoreGraphics

func stats(_ log: RecordingEventLog, _ style: ZoomStyle) -> String {
    let cfg = ZoomPlannerConfig.forSensitivity(.medium, zoomLevel: 1.8, style: style)
    let segs = ZoomPlanner.plan(log: log, config: cfg)
    let d = log.video.duration
    let tl = ZoomCameraTimeline(duration: d, videoSize: CGSize(width: log.video.width, height: log.video.height), segments: segs, cursorSamples: log.cursorSamples)
    let w = Double(log.video.width), h = Double(log.video.height)
    var zoomed = 0, moving = 0, n = 0, curOut = 0, curIn = 0
    var prev = tl.cameraRect(at: 0)
    var moves = 0; var wasMoving = false
    var si = 0
    // Pumps: full-frame stretches shorter than 1 s between two zoomed stretches.
    var pumps = 0, everZoomed = false, fullSince: Double? = nil
    let samples = log.cursorSamples
    var t = 0.0
    while t <= d {
        let r = tl.cameraRect(at: t)
        n += 1
        if r.width < 0.999 {
            zoomed += 1
            if everZoomed, let f = fullSince, t - f < 1.0 { pumps += 1 }
            everZoomed = true; fullSince = nil
        } else if fullSince == nil { fullSince = t }
        let mv = abs(r.x - prev.x) + abs(r.y - prev.y) + abs(r.width - prev.width) > 1e-5
        if mv { moving += 1 }
        if mv && !wasMoving { moves += 1 }
        wasMoving = mv; prev = r
        while si + 1 < samples.count && samples[si + 1].t <= t { si += 1 }
        if !samples.isEmpty, samples[si].inside, r.width < 0.999 {
            let cx = samples[si].x / w, cy = samples[si].y / h
            if cx < r.x || cx > r.x + r.width || cy < r.y || cy > r.y + r.height { curOut += 1 } else { curIn += 1 }
        }
        t += 1.0 / 60.0
    }

    // Clicks outside the camera rect at the moment of the click.
    var clickOut = 0
    var actionTimes: [Double] = []
    for e in log.events {
        switch e {
        case let .mouseDown(ct, x, y, _, _, inside):
            actionTimes.append(ct)
            guard inside else { continue }
            let r = tl.cameraRect(at: ct)
            let cx = x / w, cy = y / h
            if cx < r.x || cx > r.x + r.width || cy < r.y || cy > r.y + r.height { clickOut += 1 }
        case let .mouseUp(ct, _, _, _, _), let .scroll(ct, _, _, _, _, _, _), let .keyDown(ct):
            actionTimes.append(ct)
        }
    }
    actionTimes.sort()

    // Zoom-outs: ends of runs of back-to-back segments. Hold = zoom-out time - last action before it.
    var runs: [(start: Double, end: Double)] = []
    for s in segs.sorted(by: { $0.startTime < $1.startTime }) {
        if let last = runs.last, s.startTime - last.end <= 0.02 { runs[runs.count - 1].end = max(last.end, s.endTime) }
        else { runs.append((s.startTime, s.endTime)) }
    }
    var holds: [Double] = []
    for run in runs {
        if let a = actionTimes.last(where: { $0 <= run.end && $0 >= run.start }) { holds.append(run.end - a) }
    }

    let cuts = segs.reduce(0) { $0 + max(1, $1.focusKeyframes.count) }
    func pct(_ a: Int, _ b: Int) -> String { b == 0 ? "-" : String(format: "%.0f%%", 100.0 * Double(a) / Double(b)) }
    let meanHold = holds.isEmpty ? "-" : String(format: "%.2fs", holds.reduce(0, +) / Double(holds.count))
    return "\(style.rawValue): segs=\(segs.count) shots=\(cuts) moves=\(moves) (\(String(format: "%.1f", Double(moves) / d * 60))/min) zoomed=\(pct(zoomed, n)) cameraMoving=\(pct(moving, n)) cursorOffFrameWhileZoomed=\(pct(curOut, curOut + curIn)) clicksOutsideFrame=\(clickOut) meanHold=\(meanHold) zoomOuts=\(holds.count) pumps<1s=\(pumps)"
}

@main
enum ZoomMetrics {
    static func main() {
        for path in CommandLine.arguments.dropFirst() {
            guard let data = FileManager.default.contents(atPath: path),
                  let log = try? RecordingEventLog.makeDecoder().decode(RecordingEventLog.self, from: data) else { print("skip \(path)"); continue }
            var clicks = 0, keys = 0, scrolls = 0
            for e in log.events { switch e { case .mouseDown: clicks += 1; case .keyDown: keys += 1; case .scroll: scrolls += 1; default: break } }
            print(String(format: "\n%@  dur=%.0fs clicks=%d keys=%d scrollEvents=%d", (path as NSString).lastPathComponent, log.video.duration, clicks, keys, scrolls))
            print("  " + stats(log, .follow)); print("  " + stats(log, .clicks))
        }
    }
}
