// Added for Capture120: a USB dock that carries the screen, the card and the charger can drop everything at once and
// come back several times in a row. This app never sends anything to the dock; what it can do is leave everything
// alone as soon as the card or a screen drops, wait until it is calm, and write down what happened.
import AVFoundation
import AppKit
import IOKit.ps

/// One short line per event in ~/Library/Logs/Capture120/Capture120.log. If you keep a ~/Desk Logs folder (the
/// author's setup), the log goes there as ps5-picture.log and recordings for tuning go to ~/Desk Logs/PS5 frames.
enum EventLog {
    private static let home = FileManager.default.homeDirectoryForCurrentUser.path
    private static let deskLogs = home + "/Desk Logs"
    private static let ownFolder = home + "/Library/Logs/Capture120"
    private static let useDeskLogs = FileManager.default.fileExists(atPath: deskLogs)
    static let path: String = {
        if useDeskLogs { return deskLogs + "/ps5-picture.log" }
        try? FileManager.default.createDirectory(atPath: ownFolder, withIntermediateDirectories: true)
        return ownFolder + "/Capture120.log"
    }()
    /// Where "Record 2 s for tuning" saves its frames (one folder per recording inside it).
    static let framesFolder = useDeskLogs ? deskLogs + "/PS5 frames" : ownFolder + "/Frames"
    /// `framesFolder` as people read it, with ~ for the home folder.
    static var framesFolderShown: String { (framesFolder as NSString).abbreviatingWithTildeInPath }
    private static let queue = DispatchQueue(label: "capture120.log", qos: .utility)
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func write(_ what: String) {
        let now = Date(), power = Charger.now
        queue.async {
            let line = "\(stamp.string(from: now))  \(what)  [\(power)]\n"
            // Keep one older file; together they stay under 1 MB.
            if let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int, size > 500_000 {
                try? FileManager.default.removeItem(atPath: path + ".old")
                try? FileManager.default.moveItem(atPath: path, toPath: path + ".old")
            }
            if !FileManager.default.fileExists(atPath: path) {
                FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        }
    }
    static func flush() { queue.sync {} }
}

/// What the charger gives the Mac right now, e.g. "charger 50 W, battery 84%".
enum Charger {
    static var now: String {
        let watts = (IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any])?[kIOPSPowerAdapterWattsKey] as? Int
        var level = "?"
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef], let first = list.first,
           let d = IOPSGetPowerSourceDescription(info, first)?.takeUnretainedValue() as? [String: Any],
           let n = d[kIOPSCurrentCapacityKey] as? Int { level = "\(n)%" }
        return (watts.map { "charger \($0) W" } ?? "no charger") + ", battery \(level)"
    }
}

/// Notices when the card or a screen disappears and says when it is calm enough to start again.
@MainActor
final class ConnectionWatch {
    static let calmSeconds = 20.0
    var onDrop: ((String) -> Void)?
    var onChange: (() -> Void)?
    /// The capture card that is chosen; other cameras (an iPhone used as a webcam, say) come and go without stopping anything.
    var cardID: (() -> String)?
    private var lastDrop: Date?
    private var screens = NSScreen.screens.count
    private var tokens: [NSObjectProtocol] = []

    init() {
        let nc = NotificationCenter.default
        func watch(_ name: Notification.Name, _ body: @escaping @MainActor (Notification) -> Void) {
            tokens.append(nc.addObserver(forName: name, object: nil, queue: .main) { n in MainActor.assumeIsolated { body(n) } })
        }
        watch(AVCaptureDevice.wasDisconnectedNotification) { [weak self] n in
            guard let self, let d = n.object as? AVCaptureDevice, d.hasMediaType(.video), d.deviceType == .external else { return }
            if let id = cardID?(), d.uniqueID != id {
                EventLog.write("\(d.localizedName) disconnected (not the card, nothing stopped)")
                onChange?(); return
            }
            dropped("\(d.localizedName) disconnected")
        }
        watch(AVCaptureDevice.wasConnectedNotification) { [weak self] n in
            guard let d = n.object as? AVCaptureDevice, d.hasMediaType(.video) else { return }
            EventLog.write("\(d.localizedName) connected")
            self?.onChange?()
        }
        watch(AVCaptureSession.runtimeErrorNotification) { [weak self] n in
            let e = (n.userInfo?[AVCaptureSessionErrorKey] as? NSError).map { "\($0.domain) \($0.code)" } ?? "unknown"
            self?.dropped("the card stopped sending (\(e))")
        }
        watch(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in
            guard let self else { return }
            let count = NSScreen.screens.count
            defer { screens = count }
            if count < screens { dropped("a screen disconnected") } else if count > screens { EventLog.write("a screen connected") }
        }
    }

    private func dropped(_ what: String) {
        lastDrop = Date()
        EventLog.write("DROP: \(what)")
        onDrop?(what)
        onChange?()
    }

    /// Seconds still to wait after the last drop; 0 = fine to start.
    var waitSeconds: Int {
        guard let lastDrop else { return 0 }
        return max(0, Int((Self.calmSeconds - Date().timeIntervalSince(lastDrop)).rounded(.up)))
    }
}
