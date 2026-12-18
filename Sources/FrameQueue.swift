// Added for Capture120 1.3: decides which finished frame goes to the screen at each refresh.
// No Metal or windows in here, so Tests/Queue can run it against a simulated game and screen.
import Foundation

struct QueuedFrame<Buffer> {
    let time: CFTimeInterval        // when it should be on the screen
    let buffer: Buffer
    let captured: CFTimeInterval
    let generated: Bool
    let ready: CFTimeInterval       // when it was finished
}

struct FrameQueue<Buffer> {
    /// On: never carry a delay along. Off: the rules of versions 1.0–1.2.
    var prompt = true
    private(set) var skipped = 0            // generated frames left out to get back on time
    private var items: [QueuedFrame<Buffer>] = []
    private var behind = 0
    var count: Int { items.count }

    func isDue(_ deadline: CFTimeInterval) -> Bool { items.first.map { $0.time <= deadline } ?? false }

    mutating func removeAll() { items.removeAll(); behind = 0 }

    mutating func add(_ batch: [QueuedFrame<Buffer>], refresh: Double) {
        for f in batch {
            // After a hitch in the game (a frame that took 50 ms), the first in-between frame belongs to a moment that
            // has already passed. Showing it anyway pushed everything after it back by a refresh, hitch after hitch.
            if prompt, f.generated, f.time < f.ready - 0.5 * refresh { skipped += 1; continue }
            items.insert(f, at: items.firstIndex { $0.time > f.time } ?? items.count)
        }
        if items.count > 60 { items.removeFirst(items.count - 60) }      // never hold more than about half a second
    }

    /// Leaves out one frame that is due, a generated one if possible; nothing is shown at this refresh.
    mutating func leaveOutOne(deadline: CFTimeInterval, orReal: Bool) -> Bool {
        guard let first = items.first, first.time <= deadline, first.generated || orReal else { return false }
        items.removeFirst(); skipped += 1; behind = 0
        return true
    }

    /// The frame for the refresh at `deadline`, chosen at `now`. One per refresh, oldest first, so a generated frame and
    /// the real one after it land on consecutive refreshes.
    mutating func next(deadline: CFTimeInterval, refresh: Double, now: CFTimeInterval) -> QueuedFrame<Buffer>? {
        // A big hitch (≥ 2.5 refreshes behind): catch up at once.
        while items.count >= 2, items[1].time <= deadline, items[0].time < deadline - 2.5 * refresh { items.removeFirst() }
        if prompt {
            guard let first = items.first, first.time <= deadline else { return nil }
            // Was this frame due and finished in time for the refresh before? Then a frame too many is in line. Frames
            // arrive in pairs, so count shown frames, not refreshes: the old rule started over at every pair.
            behind = first.time <= deadline - refresh && first.ready <= now - refresh - 0.001 ? behind + 1 : 0
            if behind >= 12, items.count >= 2, items[1].time <= deadline {
                items.remove(at: !first.generated && items[1].generated ? 1 : 0)
                skipped += 1
                behind = 0
            }
        } else {
            if items.count >= 2, items[1].time <= deadline, items[0].time <= deadline - 1.05 * refresh {
                behind += 1
                if behind >= 20 { items.removeFirst(); behind = 0 }
            } else {
                behind = 0
            }
            guard let first = items.first, first.time <= deadline else { return nil }
        }
        return items.removeFirst()
    }
}
