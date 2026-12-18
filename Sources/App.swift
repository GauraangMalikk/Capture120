import AVFoundation
import SwiftUI

@main
struct MacFrameGenApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("Capture120", id: "main") {
            ContentView().environmentObject(model)
        }
        .windowResizability(.contentSize)
        .commands {
            CommandMenu("Picture") {
                Button(model.running ? "Stop" : "Start") { model.toggleRunning() }
                    .keyboardShortcut(.return, modifiers: .command)
                Toggle("Frame Generation", isOn: $model.interpolationEnabled)
                    .keyboardShortcut("g", modifiers: .command)
                Toggle("Improved Picture", isOn: $model.picture.enhanced)
                    .keyboardShortcut("p", modifiers: .command)
                Toggle("Show FPS", isOn: $model.showFPSOverlay)
                    .keyboardShortcut("f", modifiers: .command)
                Divider()
                Button("Record 2 Seconds for Tuning") { model.recordForTuning() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(!model.running)
            }
        }

        MenuBarExtra("Capture120", systemImage: "gamecontroller") {
            Button(model.running ? "Stop" : "Start") { model.toggleRunning() }
            Toggle("Frame Generation", isOn: $model.interpolationEnabled)
            Divider()
            Text("Version \(AppVersion.display)")
            Button("Quit") { NSApp.terminate(nil) }
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    /// Sharpness and edge smoothing are remembered.
    @Published var picture = AppModel.savedPicture() {
        didSet {
            engine.picture = picture
            if picture.enhanced != oldValue.enhanced { EventLog.write("improved picture \(picture.enhanced ? "on" : "off")") }
            UserDefaults.standard.set(picture.sharpness, forKey: "sharpness")
            UserDefaults.standard.set(picture.smoothing, forKey: "smoothing")
        }
    }

    private static func savedPicture() -> PictureSettings {
        var p = PictureSettings()
        if let v = UserDefaults.standard.object(forKey: "sharpness") as? Float { p.sharpness = v }
        if let v = UserDefaults.standard.object(forKey: "smoothing") as? Float { p.smoothing = v }
        return p
    }

    @Published var cards: [AVCaptureDevice] = []
    @Published var audioInputs: [AVCaptureDevice] = []
    @Published var cardID = ""
    @Published var audioID = ""          // "" = no audio
    @Published var multiplier = 2
    @Published var backend: InterpolatorBackend = .shader
    @Published var lowLatency = true { didSet { engine.lowLatency = lowLatency } }
    /// With console HDR on, the Elgato Game Capture Neo tone-maps to SDR itself and the picture comes
    /// out dark and dull. This applies a correction fitted from the same PS5 screen captured with HDR
    /// off and on. Live-adjustable and remembered between launches.
    @Published var brightenHDR = UserDefaults.standard.bool(forKey: "brightenHDR") {
        didSet { UserDefaults.standard.set(brightenHDR, forKey: "brightenHDR"); applyColor() }
    }
    /// 0…1 blend between the card's picture and the fully corrected one.
    @Published var brightenStrength = UserDefaults.standard.object(forKey: "fixStrength") as? Double ?? 1.0 {
        didSet { UserDefaults.standard.set(brightenStrength, forKey: "fixStrength"); applyColor() }
    }

    /// Testing aid: `--fullscreen` puts the output window into full screen on start.
    private var fullscreenOnStart = false
    /// Testing aid: `--demo <picture>` plays a moving still instead of the capture card.
    private var demoPath: String?

    private func applyColor() {
        engine.color = ColorAdjust(strength: brightenHDR ? Float(brightenStrength) : 0)
    }
    /// Measured on an M3 Pro: Apple's interpolator takes ~14 ms at 1080p for 2× but ~37 ms for 4×,
    /// so its 4× mode runs at 720p. The shader does 1080p at both (~4 ms).
    var maxLongEdge: Int { backend == .apple && multiplier >= 4 ? 1280 : 1920 }
    @Published var volume: Float = 1 { didSet { (engine.source as? CaptureCardSource)?.volume = volume } }
    @Published var running = false { didSet { if running != oldValue { updateKeepAwake() } } }
    /// While running, keeps the display and the Mac awake (no screen saver or sleep while you play
    /// with a controller and never touch the Mac), and keeps macOS from throttling the app.
    private var keepAwake: NSObjectProtocol?
    private var idle = IdleWatch()

    private func updateKeepAwake() {
        if let token = keepAwake { ProcessInfo.processInfo.endActivity(token); keepAwake = nil }
        guard running else { return }
        // Resting (no game for a while): still not throttled, so it notices the game, but the screen may sleep.
        keepAwake = ProcessInfo.processInfo.beginActivity(
            options: idle.resting ? [.userInitiatedAllowingIdleSystemSleep] : [.idleDisplaySleepDisabled, .userInitiated, .latencyCritical],
            reason: idle.resting ? "Capture120 is waiting for a game" : "Capture120 is showing the capture card")
    }
    /// No game for 10 minutes: the screen may sleep. For 30: stop, so the card, the sound and the Mac get their rest too.
    private func checkIdle(_ gameFPS: Double) {
        guard running, let action = idle.saw(gameFPS: gameFPS, at: ProcessInfo.processInfo.systemUptime) else { return }
        switch action {
        case .rest:
            EventLog.write("no game for \(Int(IdleWatch.restAfter / 60)) minutes: resting, the screen may sleep")
            updateKeepAwake()
        case .wake:
            EventLog.write("the game is back")
            updateKeepAwake()
        case .stop:
            engine.stop(reason: "Stopped by itself: no game for \(Int(IdleWatch.stopAfter / 60)) minutes. Press Start to play again.")
        }
    }
    @Published var starting = false
    @Published var stats = FrameGenStats()
    @Published var message: String?
    @Published var interpolationEnabled = true {
        didSet {
            engine.interpolationEnabled = interpolationEnabled
            if interpolationEnabled != oldValue { EventLog.write("frame generation \(interpolationEnabled ? "on" : "off")") }
        }
    }
    @Published var dropRepeats = true { didSet { engine.dropRepeats = dropRepeats } }
    @Published var showFPSOverlay = false { didSet { engine.showFPSOverlay = showFPSOverlay } }

    private let engine = FrameGenEngine()
    private let watch = ConnectionWatch()
    private var lastStats = Date.distantPast

    init() {
        EventLog.write("app opened \(AppVersion.display)")
        watch.onDrop = { [weak self] what in
            guard let self, running else { return }
            engine.stop(reason: "Stopped: \(what). Everything on the dock can drop at once. Wait until it's calm, then press Start.")
        }
        watch.onChange = { [weak self] in self?.refreshDevices() }
        watch.cardID = { [weak self] in self?.cardID ?? "" }
        // Testing aid: `--autostart [--log <file>]` starts the capture card right away and logs stats.
        let args = ProcessInfo.processInfo.arguments
        let logPath = args.firstIndex(of: "--log").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        engine.onStats = { [weak self] s in
            self?.stats = s
            self?.checkIdle(s.uniqueFPS)
            if let self, running, !idle.resting, Date().timeIntervalSince(lastStats) >= 60 {
                lastStats = Date()
                // No frame reached the screen in that second (window hidden, or just switching): there is no delay to report.
                let delay = s.latencyMs < 1 ? "delay not measured" : "\(Int(s.latencyMs.rounded())) ms (plan \(Int(s.planMs.rounded())) + wait \(Int(s.waitMs.rounded())) + screen \(Int(s.screenMs.rounded())), start \(Int(s.leadMs.rounded())) before, shortened \(s.shortened)×)"
                EventLog.write("game \(Int(s.uniqueFPS.rounded())) → \(Int(s.outputFPS.rounded())) fps, \(delay), frame \(String(format: "%.1f", s.interpolationMs)) ms, picture \(String(format: "%.1f", s.pictureMs)) ms, drawn \(s.drawnSize), missed \(s.missedRefreshes)")
            }
            if let logPath {
                let line = "in \(String(format: "%.1f", s.inputFPS)) unique \(String(format: "%.1f", s.uniqueFPS)) out \(String(format: "%.1f", s.outputFPS)) interp \(String(format: "%.1f", s.interpolationMs))ms \(s.resolution) \(s.displayHz)Hz ticks \(s.refreshes) gen \(s.generated) missed \(s.missedRefreshes) drawableWait \(String(format: "%.1f", s.drawableWaitMs))ms latency \(String(format: "%.1f", s.latencyMs))ms (plan \(String(format: "%.1f", s.planMs)) wait \(String(format: "%.1f", s.waitMs)) screen \(String(format: "%.1f", s.screenMs)); delivery \(String(format: "%.1f", s.deliveryMs)) budget \(String(format: "%.1f", s.budgetMs))) \(s.backend) picture \(String(format: "%.2f", s.pictureMs))ms drawn \(s.drawnSize) render \(s.renderResolution) toneMappedHDR \(s.toneMappedHDR) \(s.lastError ?? "")\n"
                Self.append(line, to: logPath)
            }
        }
        if args.contains("--autostart") {
            if args.contains("--4x") { multiplier = 4 }
            if args.contains("--apple") { backend = .apple }
            if args.contains("--brighten") { brightenHDR = true }
            fullscreenOnStart = args.contains("--fullscreen")
            if let i = args.firstIndex(of: "--demo"), args.indices.contains(i + 1) { demoPath = args[i + 1] }
            if args.contains("--plain") { picture.enhanced = false }
            if args.contains("--no-brighten") { brightenHDR = false }
            if args.contains("--safe-timing") { lowLatency = false }
            if let i = args.firstIndex(of: "--record"), args.indices.contains(i + 2) {
                engine.recordDir = args[i + 1]; engine.recordCount = Int(args[i + 2]) ?? 60
            }
            if let i = args.firstIndex(of: "--snapshot"), args.indices.contains(i + 1) { engine.snapshotPath = args[i + 1] }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                await self.start()
                if let logPath { Self.append("started running=\(self.running) message=\(self.message ?? "-") format=\((self.engine.source as? CaptureCardSource)?.formatDescription ?? "-")\n", to: logPath) }
            }
        }
        engine.onStopped = { [weak self] reason in
            self?.running = false
            EventLog.write("stopped\(reason.map { ": " + $0 } ?? "")")
            self?.stats = FrameGenStats()
            if let reason { self?.message = reason }
        }
        refreshDevices()
        if !Interpolator.isSupported { message = FrameGenError.unsupported.localizedDescription }
    }

    func refreshDevices() {
        cards = CaptureCardSource.videoDevices()
        audioInputs = CaptureCardSource.audioDevices()
        // The capture card wins over any other camera (an iPhone's comes and goes by itself), unless it's in use.
        let capture = cards.first { $0.localizedName.localizedCaseInsensitiveContains("capture") }
        let chosen = cards.first { $0.uniqueID == cardID }
        if chosen == nil || (!running && capture != nil && !(chosen!.localizedName.localizedCaseInsensitiveContains("capture"))) {
            let card = capture ?? cards.first
            cardID = card?.uniqueID ?? ""
            audioID = card.flatMap(CaptureCardSource.matchingAudio(for:))?.uniqueID ?? ""
        }
    }

    func cardChanged() {
        if let card = cards.first(where: { $0.uniqueID == cardID }) {
            audioID = CaptureCardSource.matchingAudio(for: card)?.uniqueID ?? ""
        }
    }

    /// Saves the next 2 seconds of the game (60 pictures) so a problem seen on screen can be looked at frame by frame.
    func recordForTuning() {
        guard running else { return }
        _ = engine.recordForTuning()
        message = "Recording the next 2 seconds of the game to \(EventLog.framesFolderShown)."
    }

    func toggleRunning() {
        if running { engine.stop(); return }
        Task { await start() }
    }

    private func start() async {
        guard !starting else { return }
        starting = true
        defer { starting = false }
        message = nil
        engine.interpolationEnabled = interpolationEnabled
        engine.dropRepeats = dropRepeats
        engine.showFPSOverlay = showFPSOverlay
        engine.lowLatency = lowLatency
        applyColor()
        engine.picture = picture

        do {
            if let demoPath {
                guard let demo = DemoSource(picture: demoPath) else { message = "Can't open \(demoPath)."; return }
                // The demo only ever opens on the MacBook's own screen, never on the dock's.
                guard let laptop = NSScreen.screens.first(where: \.isBuiltIn) else { message = "The demo needs the MacBook's own screen."; return }
                NSApp.windows.forEach { w in if w.screen != laptop { w.setFrameOrigin(laptop.visibleFrame.origin) } }
                let presenter = Presenter(frame: Self.initialWindowFrame(width: demo.width, height: demo.height, on: laptop), title: "Demo — Capture120")
                let area = laptop.visibleFrame, size = presenter.window.frame.size
                presenter.window.setFrameOrigin(NSPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2))
                try await engine.start(source: demo, presenter: presenter, multiplier: multiplier, backend: backend)
                if fullscreenOnStart { presenter.window.toggleFullScreen(nil) }
                running = true
                return
            }
            let wait = watch.waitSeconds
            if wait > 0 {
                message = "Something on the dock just dropped. Wait \(wait) s until it's calm, then press Start."
                EventLog.write("start refused, \(wait) s left"); return
            }
            guard let card = cards.first(where: { $0.uniqueID == cardID }) else {
                message = "No capture card found. Plug it in and press Refresh."; return
            }
            // Two apps on one card play the game's sound twice, and this one could change the card's format.
            if NSRunningApplication.runningApplications(withBundleIdentifier: "com.littlenginelabs.frameamp").first != nil {
                message = "FrameAmp is open. Quit it first (⌘Q), then press Start."; return
            }
            let audio = audioInputs.first { $0.uniqueID == audioID }
            let source = try CaptureCardSource(device: card, audioDevice: audio, maxLongEdge: maxLongEdge)
            // The picture goes full screen on the big screen (the LG); these controls move to the MacBook's own screen.
            let big = Self.bigScreen
            let presenter = Presenter(frame: Self.initialWindowFrame(width: source.width, height: source.height, on: big ?? NSScreen.main),
                                      title: "\(card.localizedName) — Capture120")
            if let big {
                let area = big.visibleFrame, size = presenter.window.frame.size
                presenter.window.setFrameOrigin(NSPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2))
                Self.moveControlsToLaptop(except: presenter.window)
            }
            try await engine.start(source: source, presenter: presenter, multiplier: multiplier, backend: backend)
            if big != nil || fullscreenOnStart, !presenter.window.styleMask.contains(.fullScreen) { presenter.window.toggleFullScreen(nil) }
            source.volume = volume
            lastStats = .distantPast
            EventLog.write("started: \(card.localizedName), \(source.formatDescription), \(backend.rawValue), \(multiplier)×")
            if source.sharedWithAnotherApp {
                message = "Another app (OBS?) is also using \(card.localizedName), so its current format is kept: \(source.formatDescription). For best results the card should run at 1080p60."
            }
            idle.reset()
            running = true
        } catch {
            message = error.localizedDescription
        }
    }

    private static func append(_ line: String, to path: String) {
        if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(Data(line.utf8)); h.closeFile() }
        else { FileManager.default.createFile(atPath: path, contents: Data(line.utf8)) }
    }

    /// The screen the game belongs on: the largest one that isn't the MacBook's own. None (a Mac with one screen): nil.
    static var bigScreen: NSScreen? {
        NSScreen.screens.filter { !$0.isBuiltIn }.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }
    /// Puts this app's own windows (the controls) in the middle of the MacBook's screen, if they are elsewhere.
    private static func moveControlsToLaptop(except output: NSWindow) {
        guard let laptop = NSScreen.screens.first(where: \.isBuiltIn) else { return }
        for w in NSApp.windows where w !== output && w.isVisible && w.styleMask.contains(.titled) && !(w is NSPanel) {
            guard w.screen != laptop, !w.styleMask.contains(.fullScreen) else { continue }
            let area = laptop.visibleFrame, size = w.frame.size
            w.setFrameOrigin(NSPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2))
        }
    }

    /// 16:9-ish window that fits comfortably on the current screen.
    private static func initialWindowFrame(width: Int, height: Int, on screen: NSScreen? = NSScreen.main) -> NSRect {
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let scale = min(visible.width * 0.8 / Double(width), visible.height * 0.8 / Double(height), 1)
        return NSRect(x: 0, y: 0, width: Double(width) * scale, height: Double(height) * scale)
    }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            cardSection.disabled(model.running)

            Divider()

            Form {
                Picker("Method", selection: $model.backend) {
                    Text("Fast GPU shader (~4 ms, lowest latency)").tag(InterpolatorBackend.shader)
                    Text("Apple ML (~14 ms, smoother on fine detail)").tag(InterpolatorBackend.apple)
                }
                .disabled(model.running)
                Picker("Mode", selection: $model.multiplier) {
                    Text("2× · 30 → 60 fps").tag(2)
                    Text(model.backend == .apple ? "4× · 30 → 120 fps · 720p (120 Hz screen)" : "4× · 30 → 120 fps (120 Hz screen)").tag(4)
                }
                .disabled(model.running)
                Toggle("Improved picture (⌘P to compare on/off)", isOn: $model.picture.enhanced)
                if model.picture.enhanced {
                    Slider(value: $model.picture.sharpness, in: 0...1) {
                        Text("Sharpness \(Int((model.picture.sharpness * 100).rounded()))")
                    }
                    Slider(value: $model.picture.smoothing, in: 0...1) {
                        Text("Edge smoothing \(Int((model.picture.smoothing * 100).rounded()))")
                    }
                }
                Toggle("Low latency (off: smoother, about 8 ms slower)", isOn: $model.lowLatency)
                Toggle("Fix console HDR (the card tone-maps it dark)", isOn: $model.brightenHDR)
                if model.brightenHDR {
                    Slider(value: $model.brightenStrength, in: 0...1) {
                        Text("Strength \(Int((model.brightenStrength * 100).rounded()))%")
                    }
                }
                if model.stats.toneMappedHDR && !model.brightenHDR {
                    Text("The picture tops out at the card's HDR tone-mapping level. Console HDR looks on: turn on Fix console HDR.")
                        .font(.caption).foregroundStyle(.orange)
                }
                Toggle("Generate frames (⌘G to compare on/off)", isOn: $model.interpolationEnabled)
                Toggle("Show FPS on the output (⌘F)", isOn: $model.showFPSOverlay)
                Toggle("Drop repeated frames (keep on for 30 fps games)", isOn: $model.dropRepeats)
                Slider(value: $model.volume, in: 0...1) { Text("Game volume") }
                Button("Record 2 s for tuning (⌘⇧R)") { model.recordForTuning() }
                    .disabled(!model.running)
                    .help("Saves the next 2 seconds of the game to \(EventLog.framesFolderShown), to look at a problem frame by frame")
            }

            HStack {
                Button(model.running ? "Stop" : "Start") { model.toggleRunning() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.starting)
                if model.starting { ProgressView().controlSize(.small) }
                Spacer()
            }

            if model.running { statsView }

            if let message = model.message {
                Text(message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }

            Text(hint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 460)
    }

    private var cardSection: some View {
        Form {
            HStack {
                Picker("Device", selection: $model.cardID) {
                    if model.cards.isEmpty { Text("No capture devices").tag("") }
                    ForEach(model.cards, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                }
                .onChange(of: model.cardID) { model.cardChanged() }
                Button("Refresh") { model.refreshDevices() }
            }
            Picker("Audio", selection: $model.audioID) {
                Text("None").tag("")
                ForEach(model.audioInputs, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
            }
        }
    }

    private var statsView: some View {
        let s = model.stats
        return VStack(alignment: .leading, spacing: 4) {
            Text("Input \(Int(s.inputFPS.rounded())) fps · game \(Int(s.uniqueFPS.rounded())) fps → output **\(Int(s.outputFPS.rounded())) fps**")
            Text("Capture → screen **\(Int(s.latencyMs.rounded())) ms** · \(s.backend) \(String(format: "%.1f", s.interpolationMs)) ms")
            Text("Drawn \(s.drawnSize) from \(s.resolution) · picture \(String(format: "%.1f", s.pictureMs)) ms · game renders \(s.renderResolution.isEmpty ? "…" : (s.renderResolution.first?.isNumber == true ? "≈" + s.renderResolution : s.renderResolution)) · display \(s.displayHz) Hz")
                .foregroundStyle(.secondary)
            if let err = s.lastError { Text(err).foregroundStyle(.orange) }
        }
        .font(.callout.monospacedDigit())
    }

    private var hint: String {
        "Full screen: the green button. The LG runs at 60 Hz, so use 2×; the MacBook screen fits 4×. Generated frames add about one game frame of delay (~33 ms at 30 fps). Based on MacFrameGen by Pablo Souza (GPL 3)."
    }
}

extension NSScreen {
    var isBuiltIn: Bool {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID).map { CGDisplayIsBuiltin($0) != 0 } ?? false
    }
}

/// The version build.sh stamps into Info.plist from the VERSION file.
enum AppVersion {
    static var display: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}
