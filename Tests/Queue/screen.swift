// The whole way from card to a 60 Hz monitor: FrameQueue, then the drawing, then a screen that shows one frame per refresh in order.
// The drawing has to wait while the graphics chip is busy making an in-between frame, as in the real app.
import Foundation
struct Screen { var delay = 0.0, worst = 0.0, fps = 0.0, line = 0.0, lead = 0.0, lates = 0.0, uneven = 0.0 }
func runScreen(new: Bool, hitches: Double, making: Double, drawing: Double, savedEarly: Double = 0, seconds: Double = 600) -> Screen {
    var g = RNG(s: 7); let R = 1 / 60.0, slot = 1 / 59.94
    func normal(_ m: Double, _ sd: Double) -> Double { m + sd * sqrt(-2 * log(Double.random(in: 1e-9...1, using: &g))) * cos(2 * .pi * Double.random(in: 0...1, using: &g)) }
    var q = FrameQueue<Int>(); var arrivals: [(Double, Double, [QueuedFrame<Int>])] = [], took: [Double] = [], interval = 1 / 30.0, pts = 1.0
    while pts < seconds {
        let gap = Double.random(in: 0...1, using: &g) < hitches ? 3 * slot : 2 * slot
        pts += gap; interval = interval * 0.8 + gap * 0.2
        let target = max(R, interval / 2), t = max(0.004, normal(making, 0.0012)) - savedEarly, s = took.sorted()
        let budget = s.count < 10 ? 0.02 : s[s.count * 9 / 10] + 0.001, show = pts + 0.007 + budget + max(0, interval - target), ready = pts + 0.007 + t
        let n = max(Int((gap / target).rounded()) - 1, 0), step = gap / Double(n + 1); var b: [QueuedFrame<Int>] = []
        for i in 0..<n { let o = step * Double(n - i); b.append(.init(time: show - o, buffer: 0, captured: pts - o, generated: true, ready: ready)) }
        b.append(.init(time: show, buffer: 1, captured: pts, generated: false, ready: ready + savedEarly))
        arrivals.append((pts + 0.0085, ready, b)); took.append(t); if took.count > 60 { took.removeFirst() }
    }
    var pacer = ScreenPacer(), lead = 0.009, offsets: [Double] = [], usual: Double?, late = 0, checked = 0      // the last four: 1.3's rules
    var i = 0, busy = 0, k = 60, id = 0, line: [(Int, Double, Double, Double)] = [], seen: [(Double, Int, Double, Double)] = []
    var delays: [Double] = [], lines: [Double] = [], leads: [Double] = [], last = 0.0, lates = 0.0, holds = 0.0, want = 0
    while Double(k) * R < seconds - 1 {
        let vsync = Double(k) * R, target = vsync + R; k += 1
        // the screen takes the oldest finished frame at each refresh and it is visible one refresh later
        if let f = line.first, f.1 <= vsync { line.removeFirst(); seen.append((vsync + R, f.0, f.2, f.3)) } else { holds += 1 }
        while let s = seen.first, s.0 <= vsync {                                    // the app hears about it afterwards
            seen.removeFirst(); let off = s.0 - s.2; delays.append(s.0 - s.3); lines.append(off); if off > last + 0.5 * R { lates += 1 }; last = off
            if new { pacer.shown(id: s.1, planned: s.2, real: s.0, refresh: R) }
            else if let u = usual { checked += 1; if off > u + R / 2 { late += 1 }; if checked >= 100 { if late > 2, lead < R { lead = min(lead + 0.002, R) }; checked = 0; late = 0 } }
            else { offsets.append(off); if offsets.count >= 90 { usual = offsets.sorted()[45] } }
        }
        let l = new ? pacer.lead : (usual == nil || lead >= R ? R : lead), latest = max(target - l, vsync)
        var now = new ? vsync : latest
        while i < arrivals.count, arrivals[i].1 <= now { q.add(arrivals[i].2, refresh: R); i += 1 }
        while new, !q.isDue(target), i < arrivals.count, arrivals[i].1 <= latest { now = arrivals[i].1; q.add(arrivals[i].2, refresh: R); i += 1 }
        leads.append(target - now)
        if new {
            if want == 0, pacer.shouldShorten(now: now, next: id + 1) { want = 1 }
            if want > 0 { if q.leaveOutOne(deadline: target, orReal: want > 4) { want = 0; continue }; want += 1 }
        }
        guard let f = q.next(deadline: target, refresh: R, now: now) else { continue }
        while busy < arrivals.count, arrivals[busy].1 <= now { busy += 1 }
        var start = now + 0.0003
        if busy < arrivals.count, arrivals[busy].0 <= start, arrivals[busy].1 > start { start = arrivals[busy].1 }        // the chip is making a frame
        else if busy < arrivals.count, arrivals[busy].0 < start + 0.001 { start = arrivals[busy].1 }
        id += 1; line.append((id, start + max(0.001, normal(drawing, 0.0008)), target, f.captured))
    }
    let d = delays.sorted(), m = seconds / 60
    return Screen(delay: delays.reduce(0, +) / Double(d.count) * 1000, worst: d[d.count * 95 / 100] * 1000, fps: Double(d.count) / (seconds - 2), line: lines.reduce(0, +) / Double(lines.count) * 1000,
                  lead: leads.reduce(0, +) / Double(leads.count) * 1000, lates: lates / m, uneven: holds / m)
}
func screenTest() -> Bool {
    var ok = true
    print("\n60 Hz monitor   | rules | delay ms (95%) | screen part | start | fps  | late /min | held /min")
    for (name, h, mk, dr) in [("steady 30 fps", 0.0, 0.008, 0.0025), ("29 fps", 0.07, 0.008, 0.0025), ("27 fps", 0.22, 0.0085, 0.003), ("busy Mac", 0.03, 0.011, 0.005)] {
        var r: [Screen] = []
        for new in [false, true] { let x = runScreen(new: new, hitches: h, making: mk, drawing: dr); r.append(x)
            print(name.padding(toLength: 15, withPad: " ", startingAt: 0), new ? "| 1.4  " : "| 1.3  ", String(format: "| %5.1f (%5.1f)  | %5.1f       | %4.1f  | %4.1f | %5.1f     | %5.0f", x.delay, x.worst, x.line, x.lead, x.fps, x.lates, x.uneven)) }
        if r[1].delay > r[0].delay - 3 || r[1].fps < r[0].fps - 2 { ok = false }
    }
    return ok
}

/// Only the line to the screen: it grows by itself now and then, and a frame left out shortens it. Counts frames left out.
func leftOut(refresh R: Double, growEvery: Double, minutes: Double = 10) -> (total: Int, worstMinute: Int, average: Double) {
    var g = RNG(s: 11), pacer = ScreenPacer(), line = 2.0, id = 0, perMinute: [Int: Int] = [:], sum = 0.0, n = 0, now = 0.0
    while now < minutes * 60 {
        now += R; id += 1
        if Double.random(in: 0...1, using: &g) < R / growEvery { line = min(line + 1, 4) }
        if pacer.shouldShorten(now: now, next: id + 1) { perMinute[Int(now / 60), default: 0] += 1; line = max(line - 1, 2) }
        pacer.shown(id: id, planned: now, real: now + line * R, refresh: R); sum += line * R * 1000; n += 1
    }
    return (pacer.shortened, perMinute.values.max() ?? 0, sum / Double(n))
}
func pacerTest() -> Bool {
    let slow = leftOut(refresh: 1 / 60.0, growEvery: 3), fast = leftOut(refresh: 1 / 120.0, growEvery: 3)
    print("\nframes left out in 10 minutes: 60 Hz \(slow.total) (line \(String(format: "%.1f", slow.average)) ms), 120 Hz \(fast.total), most in a minute \(fast.worstMinute) (line \(String(format: "%.1f", fast.average)) ms)")
    return fast.worstMinute <= 2 && fast.total <= 11 && slow.total > 20
}
func idleTest() -> Bool {
    var ok = true
    func check(_ what: String, _ good: Bool) { if !good { ok = false; print("  wrong: \(what)") } }
    // One value a second; returns when each action came.
    func play(_ fps: (Int) -> Double, seconds: Int) -> [String] {
        var w = IdleWatch(), out: [String] = []
        for t in 0..<seconds { if let a = w.saw(gameFPS: fps(t), at: Double(t) + 5000) { out.append("\(a)@\(t)") } }
        return out
    }
    check("a game never rests", play({ _ in 30 }, seconds: 7200).isEmpty)
    check("PS5 off: rest at 10 min, stop at 30", play({ _ in 0 }, seconds: 1801) == ["rest@600", "stop@1800"])
    check("a 9 minute break does nothing", play({ $0 < 100 || $0 > 640 ? 30 : 0 }, seconds: 3000).isEmpty)
    check("back after 15 minutes: wakes, doesn't stop", play({ $0 < 100 || $0 > 1000 ? 30 : 0 }, seconds: 1900) == ["rest@700", "wake@1001"])
    check("a moving picture now and then keeps it going", play({ $0 % 500 == 0 ? 20 : 0 }, seconds: 7200).isEmpty)
    return ok
}
