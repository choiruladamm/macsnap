// Human-like input driver. Reads steps from stdin, one per line:
// move X Y [dur]   | click | dclick | rclick | drag X Y [dur] | scroll DY N | wait S | hover X Y S (move then idle jitter)
import AppKit
import Foundation

var rng = SystemRandomNumberGenerator()
func r(_ a: Double, _ b: Double) -> Double { Double.random(in: a...b, using: &rng) }
var pos = CGPoint(x: NSEvent.mouseLocation.x, y: NSScreen.screens[0].frame.height - NSEvent.mouseLocation.y)
let src = CGEventSource(stateID: .hidSystemState)
var buttonDown = false

func post(_ type: CGEventType, _ p: CGPoint, _ btn: CGMouseButton = .left, clicks: Int64 = 1) {
    let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: btn)!
    e.setIntegerValueField(.mouseEventClickState, value: clicks)
    e.post(tap: .cghidEventTap)
}
func sleep(_ s: Double) { Thread.sleep(forTimeInterval: max(0, s)) }

/// Minimum-jerk move along a slightly curved path, with overshoot + correction on long moves.
func move(to target: CGPoint, duration: Double? = nil) {
    let start = pos
    let dist = hypot(target.x - start.x, target.y - start.y)
    guard dist > 0.5 else { return }
    // Fitts-ish duration
    let dur = duration ?? (0.18 + 0.11 * log2(dist / 8 + 1)) * r(0.9, 1.2)
    let overshoot = dist > 250 && r(0, 1) < 0.6
    let aim: CGPoint = overshoot
        ? CGPoint(x: target.x + (target.x - start.x) / dist * r(6, 16), y: target.y + (target.y - start.y) / dist * r(4, 12))
        : target
    let bend = r(-0.12, 0.12) * dist
    let nx = -(aim.y - start.y) / max(dist, 1), ny = (aim.x - start.x) / max(dist, 1)
    let steps = max(6, Int(dur * 120))
    for i in 1...steps {
        let t = Double(i) / Double(steps)
        let s = t * t * t * (10 - 15 * t + 6 * t * t)
        let arc = sin(.pi * s) * bend
        var p = CGPoint(x: start.x + (aim.x - start.x) * s + nx * arc, y: start.y + (aim.y - start.y) * s + ny * arc)
        if i < steps { p.x += r(-0.4, 0.4); p.y += r(-0.4, 0.4) }
        pos = p
        post(buttonDown ? .leftMouseDragged : .mouseMoved, p)
        sleep(dur / Double(steps))
    }
    if overshoot {
        sleep(r(0.05, 0.12))
        let s0 = pos
        let n = 14
        for i in 1...n {
            let t = Double(i) / Double(n); let s = t * t * (3 - 2 * t)
            pos = CGPoint(x: s0.x + (target.x - s0.x) * s, y: s0.y + (target.y - s0.y) * s)
            post(buttonDown ? .leftMouseDragged : .mouseMoved, pos)
            sleep(0.012)
        }
    }
    pos = target
}

func idle(_ seconds: Double) {
    // Hand resting on the mouse: tiny drift every ~150 ms.
    let end = Date().addingTimeInterval(seconds)
    let anchor = pos
    while Date() < end {
        sleep(r(0.12, 0.25))
        if r(0, 1) < 0.35 {
            pos = CGPoint(x: anchor.x + r(-1.2, 1.2), y: anchor.y + r(-1.2, 1.2))
            post(.mouseMoved, pos)
        }
    }
}

func click(_ btn: CGMouseButton = .left, count: Int = 1) {
    let (d, u): (CGEventType, CGEventType) = btn == .right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
    for c in 1...count {
        post(d, pos, btn, clicks: Int64(c)); sleep(r(0.06, 0.11))
        post(u, pos, btn, clicks: Int64(c)); if c < count { sleep(r(0.08, 0.13)) }
    }
}

func scroll(_ dy: Int32, _ n: Int) {
    for i in 0..<n {
        // trackpad-like burst: ramps up then decays
        let k = sin(.pi * Double(i + 1) / Double(n + 1))
        let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 1, wheel1: Int32(Double(dy) * (0.4 + k)), wheel2: 0, wheel3: 0)!
        e.location = pos
        e.post(tap: .cghidEventTap)
        sleep(0.016)
    }
}

func key(_ code: CGKeyCode, flags: String = "") {
    var fl: CGEventFlags = []
    if flags.contains("cmd") { fl.insert(.maskCommand) }
    if flags.contains("shift") { fl.insert(.maskShift) }
    if flags.contains("opt") { fl.insert(.maskAlternate) }
    let dn = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)!; dn.flags = fl; dn.post(tap: .cghidEventTap)
    sleep(r(0.05, 0.09))
    let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)!; up.flags = fl; up.post(tap: .cghidEventTap)
}

func typeText(_ text: String) {
    for ch in text {
        let units = Array(String(ch).utf16)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down)!
            e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            e.post(tap: .cghidEventTap)
            if down { sleep(r(0.03, 0.07)) }
        }
        var gap = r(0.06, 0.17)
        if ch == " " { gap += r(0.0, 0.12) }
        if ".,".contains(ch) { gap += r(0.2, 0.5) }
        if r(0, 1) < 0.03 { gap += r(0.4, 0.9) } // thinking pause
        sleep(gap)
    }
}

while let line = readLine() {
    let f = line.split(separator: " ").map(String.init)
    guard let cmd = f.first, !cmd.hasPrefix("#") else { continue }
    let d = f.dropFirst().compactMap(Double.init)
    switch cmd {
    case "move": move(to: CGPoint(x: d[0], y: d[1]), duration: d.count > 2 ? d[2] : nil)
    case "hover": move(to: CGPoint(x: d[0], y: d[1])); idle(d[2])
    case "click": sleep(r(0.08, 0.2)); click()
    case "dclick": sleep(r(0.08, 0.2)); click(count: 2)
    case "rclick": sleep(r(0.08, 0.2)); click(.right)
    case "drag":
        sleep(0.1); post(.leftMouseDown, pos); buttonDown = true; sleep(r(0.15, 0.25))
        move(to: CGPoint(x: d[0], y: d[1]), duration: d.count > 2 ? d[2] : nil)
        sleep(r(0.12, 0.2)); post(.leftMouseUp, pos); buttonDown = false
    case "scroll": scroll(Int32(d[0]), Int(d[1]))
    case "wait": idle(d[0])
    case "sekey":
        let t = Process(); t.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        let mods = f.count > 2 ? " using {\(f[2]) down}" : ""
        t.arguments = ["-e", "tell application \"System Events\" to key code \(f[1])\(mods)"]
        try? t.run(); t.waitUntilExit()
    case "type": typeText(String(line.dropFirst(5)))
    case "key": key(CGKeyCode(d[0]), flags: f.count > 2 ? f[2] : "")
    default: FileHandle.standardError.write("bad: \(line)\n".data(using: .utf8)!)
    }
}
