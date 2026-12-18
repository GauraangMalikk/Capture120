// A simulated game, card and 60 Hz screen around the real FrameQueue. Prints the delay up to the refresh
// (the screen's own delay comes on top) and how even the picture is.
import Foundation
struct RNG: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s } }
func run(prompt: Bool, hitches: Double, base: Double = 2, long: Double = 3, seconds: Double = 300) -> (delay: Double, worst: Double, fps: Double, skips: Double, holds: Double) {
    var g = RNG(s: 42); let R = 1 / 60.0, slot = 1 / 59.94
    func normal(_ m: Double, _ sd: Double) -> Double { m + sd * sqrt(-2 * log(Double.random(in: 1e-9...1, using: &g))) * cos(2 * .pi * Double.random(in: 0...1, using: &g)) }
    var q = FrameQueue<Int>(); q.prompt = prompt
    var arrivals: [(Double, [QueuedFrame<Int>])] = [], took: [Double] = [], interval = 1 / 30.0, pts = 1.0
    while pts < seconds {
        let gap = Double.random(in: 0...1, using: &g) < hitches ? long * slot : base * slot
        pts += gap; interval = interval * 0.8 + gap * 0.2
        let target = max(R, interval / 2), t = max(0.005, normal(0.0085, 0.0015)), s = took.sorted()
        let budget = s.count < 10 ? 0.02 : s[s.count * 9 / 10] + 0.001
        let show = pts + 0.001 + budget + max(0, interval - target), ready = pts + 0.001 + t
        let n = max(Int((gap / target).rounded()) - 1, 0), step = gap / Double(n + 1)
        var batch: [QueuedFrame<Int>] = []
        for i in 0..<n { let o = step * Double(n - i); batch.append(.init(time: show - o, buffer: 0, captured: pts - o, generated: true, ready: ready)) }
        batch.append(.init(time: show, buffer: 1, captured: pts, generated: false, ready: ready))
        arrivals.append((ready, batch)); took.append(t); if took.count > 60 { took.removeFirst() }
    }
    var i = 0, k = 60.0, delays: [Double] = [], holds = 0, ticks = 0
    while k * R < seconds - 1 {
        let deadline = k * R, now = deadline - 0.009; k += 1; ticks += 1
        while i < arrivals.count, arrivals[i].0 <= now { q.add(arrivals[i].1, refresh: R); i += 1 }
        if let f = q.next(deadline: deadline, refresh: R, now: now) { delays.append(deadline - f.captured) } else { holds += 1 }
    }
    let m = Double(ticks) * R / 60, d = delays.sorted()
    return (delays.reduce(0, +) / Double(delays.count) * 1000, d[d.count * 95 / 100] * 1000, Double(delays.count) / (m * 60), Double(q.skipped) / m, Double(holds) / m)
}
var ok = true
print("game            | rules | delay ms (95%) | fps shown | left out /min | held /min")
for (name, h, base, long) in [("steady 30 fps", 0.0, 2.0, 3.0), ("29 fps", 0.07, 2, 3), ("27 fps", 0.22, 2, 3), ("25 fps", 0.4, 2, 3), ("30, long hitch", 0.02, 2, 6), ("51 fps", 0.18, 1, 2), ("60 fps menu", 0, 1, 2)] {
    var r: [(delay: Double, worst: Double, fps: Double, skips: Double, holds: Double)] = []
    for p in [false, true] { let x = run(prompt: p, hitches: h, base: base, long: long); r.append(x)
        print(name.padding(toLength: 15, withPad: " ", startingAt: 0), p ? "| new  " : "| old  ", String(format: "| %5.1f (%5.1f)  | %5.1f     | %6.0f        | %5.0f", x.delay, x.worst, x.fps, x.skips, x.holds)) }
    // The deal with Low latency on: a hitch holds the picture for one refresh instead of delaying everything after it.
    // Each frame per second given up must buy at least 1.5 ms, and never more than 5 of them.
    let saved = r[0].delay - r[1].delay, lost = r[0].fps - r[1].fps
    if saved < -0.5 || lost > 5 || (lost > 0.5 && saved < 1.5 * lost) { ok = false }
}
print(ok ? "PASS  frame queue" : "FAIL  frame queue")
let okScreen = screenTest()
print(okScreen ? "PASS  line to the screen" : "FAIL  line to the screen")
let okPacer = pacerTest()
print(okPacer ? "PASS  calm at 120 Hz" : "FAIL  calm at 120 Hz")
let okIdle = idleTest()
print(okIdle ? "PASS  rests without a game" : "FAIL  rests without a game")
exit(ok && okScreen && okPacer && okIdle ? 0 : 1)
