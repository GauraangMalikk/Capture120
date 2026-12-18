// Added for Capture120 1.4: keeps the line between the app and the screen as short as it can be.
// No Metal or windows in here, so Tests/Queue can run it against a simulated screen.
//
// The screen shows one frame per refresh, in order. If one frame is finished too late, it and every frame after it
// appear a refresh later, until a refresh passes without a new frame (on the LG: 17 → 33 ms).
import Foundation

struct ScreenPacer {
    /// A frame that is finished is drawn at once. If the next one is still being made, the app waits for it until this
    /// long before the refresh, in seconds. (1.3 always drew 9 ms before, often while the chip was busy with the next frame.)
    private(set) var lead = 0.006
    private(set) var shortened = 0          // times a frame was left out to shorten the line
    static let shortest = 0.005
    /// On a 120 Hz screen a longer line costs only 8 ms, and 1.4 left out up to 49 frames a minute there: at most one a minute (1.5).
    static let fastRefresh = 0.012, fastPause = 60.0

    private var best: Double?               // shortest steady line seen on this screen, in refreshes
    private var recent: [Double] = []       // the last few frames' lines
    private var ignoreUpTo = 0              // frames already on their way when the line was shortened
    private var before: Double?             // the line before shortening, to see whether it helped
    private var notBefore: CFTimeInterval = 0, pause = 10.0
    private var lateAt: [CFTimeInterval] = []
    private var calmSince: CFTimeInterval = 0, calmNeeded = 15.0
    private var fast = false

    /// Another screen or window size: learn again.
    mutating func reset() { self = ScreenPacer() }

    /// Frame number `id`, meant for the refresh at `planned`, really appeared at `real`.
    mutating func shown(id: Int, planned: CFTimeInterval, real: CFTimeInterval, refresh: Double) {
        let line = (real - planned) / refresh
        fast = refresh < Self.fastRefresh
        if id <= ignoreUpTo { return }
        if let last = recent.last, line > last + 0.5 { late(at: real, refresh: refresh) }
        recent.append(line)
        if recent.count > 6 { recent.removeFirst() }
        guard recent.count == 6, let steady = recent.max() else { return }
        best = min(best ?? steady, steady)
        if let b = before {
            before = nil
            if steady < b - 0.5 { pause = 10 } else { notBefore = max(notBefore, real + pause); pause = min(pause * 2, 300) }   // didn't help: try less often
        }
        // Calm for a while: start a little later again. Every relapse doubles the wait.
        if calmSince == 0 { calmSince = real }
        if lead > Self.shortest, real - calmSince > calmNeeded { lead = max(lead - 0.001, Self.shortest); calmSince = real }
    }

    private mutating func late(at now: CFTimeInterval, refresh: Double) {
        lateAt = lateAt.filter { now - $0 < 10 } + [now]
        calmSince = now
        if lateAt.count >= 3 {                // one is chance; three in ten seconds means starting earlier
            lead = min(lead + 0.001, refresh)
            calmNeeded = min(calmNeeded * 1.5, 120)
            lateAt = []
        }
    }

    /// True when the line is longer than this screen needs: leave out one frame. `next` is the number of the next frame drawn.
    mutating func shouldShorten(now: CFTimeInterval, next: Int) -> Bool {
        guard before == nil, now >= notBefore, recent.count == 6, let shortest = recent.min(), let best else { return false }
        // Longer than it has been, or long from the start (then it's worth a try).
        guard shortest > best + 0.5 || shortest > 1.5 else { return false }
        before = shortest; ignoreUpTo = next - 1; recent = []; shortened += 1
        if fast { notBefore = now + Self.fastPause }
        return true
    }
}
