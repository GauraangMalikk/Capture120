// Added for Capture120 1.5: left open with the console off, the app kept the screen awake and the card busy for hours.
// No windows or Metal in here, so Tests/Queue can check it.
import Foundation

struct IdleWatch {
    enum Action { case rest, wake, stop }
    static let restAfter = 600.0        // no moving picture for 10 minutes: the screen may go to sleep again
    static let stopAfter = 1800.0       // 30 minutes: stop, which lets go of the card and the sound

    private(set) var resting = false
    private var stillSince: TimeInterval?

    mutating func reset() { self = IdleWatch() }

    /// Once a second: how many new game frames came in, and the time (any clock that counts in seconds).
    mutating func saw(gameFPS: Double, at now: TimeInterval) -> Action? {
        if gameFPS >= 1.5 {
            stillSince = nil
            if resting { resting = false; return .wake }
            return nil
        }
        guard let since = stillSince else { stillSince = now; return nil }
        if now - since >= Self.stopAfter { reset(); return .stop }
        if !resting, now - since >= Self.restAfter { resting = true; return .rest }
        return nil
    }
}
