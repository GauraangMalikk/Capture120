import AppKit
import CoreVideo
import Metal
import QuartzCore

/// Shows paced output frames in a normal resizable window that can go full screen.
///
/// Frames are drawn with Metal straight into a CAMetalLayer on each display refresh, with only two
/// drawables in flight, so nothing queues up between "frame is due" and "frame is on screen". In
/// full screen this also lets macOS send the layer directly to the display, skipping a compositor pass.
final class Presenter: NSObject, NSWindowDelegate {
    private typealias Item = QueuedFrame<CVPixelBuffer>

    let window: NSWindow
    var onClose: (() -> Void)?

    private let view = MetalView()
    private var displayLink: CADisplayLink?
    private let lock = NSLock()
    private var queue = FrameQueue<CVPixelBuffer>()
    private var planSum = 0.0, waitSum = 0.0, screenSum = 0.0
    private var refreshLength = 1.0 / 60
    private var onScreen: CVPixelBuffer?   // keep the shown buffer alive while the GPU reads it
    private var shownCount = 0
    private var tickCount = 0
    private var lastTickTarget: CFTimeInterval = 0
    private var missedRefreshes = 0
    private var maxDrawableWait = 0.0
    private var latencySum = 0.0
    private var latencyCount = 0
    private var closing = false
    private let fpsLabel = NSTextField(labelWithString: "")

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let scaler: PictureScaler
    private var _picture = PictureSettings()
    /// Sharpness and edge smoothing; can change while running.
    var picture: PictureSettings {
        get { lock.withLock { _picture } }
        set { lock.withLock { _picture = newValue } }
    }
    /// Low latency: draw a frame the moment it is finished, wait for one that is nearly finished, and never carry a delay along.
    var lateStart: Bool {
        get { lock.withLock { _lateStart } }
        set { lock.withLock { _lateStart = newValue; queue.prompt = newValue } }
    }
    private var _lateStart = true
    private var pacer = ScreenPacer()       // keeps the line to the screen short
    private var drawnID = 0
    private var shortening = 0              // > 0: a frame is to be left out, for this many refreshes already
    private let arrived = DispatchSemaphore(value: 0)
    private var waiting = false             // only signal when someone waits, or the signals pile up
    private var startSum = 0.0, startCount = 0
    private(set) var pictureMs = 0.0        // GPU time of the picture stage (moving average)
    private var textureCache: CVMetalTextureCache?

    init(frame: NSRect, title: String) {
        window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = title
        window.contentAspectRatio = frame.size
        window.collectionBehavior = [.fullScreenPrimary]
        window.isOpaque = true
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false

        device = MTLCreateSystemDefaultDevice()!
        commandQueue = device.makeCommandQueue()!
        scaler = try! PictureScaler(device: device)
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)

        let layer = view.metalLayer
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        // Say what the colours are, so macOS matches them to the screen (untagged looks too vivid on the MacBook).
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.framebufferOnly = false        // written by a compute shader
        // 3, not 2: in full screen the display keeps a drawable until its refresh is over, and with
        // only 2 the next one wasn't free in time (measured 15–23 ms waits → missed refreshes). We
        // still present exactly one frame per refresh, so the third adds no queueing.
        layer.maximumDrawableCount = 3
        layer.displaySyncEnabled = true
        layer.isOpaque = true
        layer.backgroundColor = NSColor.black.cgColor
        window.contentView = view

        // FPS / latency readout in the top-left corner.
        fpsLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        fpsLabel.textColor = .white
        fpsLabel.wantsLayer = true
        fpsLabel.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        fpsLabel.layer?.cornerRadius = 6
        fpsLabel.isHidden = true
        fpsLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(fpsLabel)
        NSLayoutConstraint.activate([
            fpsLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            fpsLabel.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
        ])
        super.init()
        window.delegate = self
    }

    /// Presentation runs on its own high-priority thread: on the main thread, UI updates and window
    /// work occasionally delayed a refresh callback long enough to miss it.
    private var renderThread: Thread?

    func show() {
        if window.frame.origin == .zero { window.center() }      // the demo has already chosen its place
        window.makeKeyAndOrderFront(nil)
        updateDrawableSize()
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        displayLink = link
        let thread = Thread {
            link.add(to: .current, forMode: .common)
            while !Thread.current.isCancelled { RunLoop.current.run(mode: .default, before: .distantFuture) }
        }
        thread.name = "Capture120 presenter"
        thread.qualityOfService = .userInteractive
        thread.start()
        renderThread = thread
    }

    /// Drawable size follows the view; set on the main thread whenever the window changes.
    private func updateDrawableSize() {
        // Full screen: draw the panel's own pixels. The LG's desktop is drawn at 5120×2880 and then shrunk
        // to 3840×2160, which would soften a picture that was already scaled once.
        var scale = window.backingScaleFactor
        if window.styleMask.contains(.fullScreen), let screen = window.screen, let native = Self.nativeWidth(of: screen) {
            scale = native / screen.frame.width
        }
        let size = CGSize(width: (view.bounds.width * scale).rounded(), height: (view.bounds.height * scale).rounded())
        guard size.width >= 1, size.height >= 1, view.metalLayer.drawableSize != size else { return }
        view.metalLayer.drawableSize = size
        // Another size or screen has its own timing: learn it again.
        lock.withLock { pacer.reset(); shortening = 0 }
    }

    /// The panel's real width in pixels, whatever size the desktop is set to.
    static func nativeWidth(of screen: NSScreen) -> CGFloat? {
        guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let modes = CGDisplayCopyAllDisplayModes(id, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode]
        else { return nil }
        return modes.filter { $0.ioFlags & UInt32(kDisplayModeNativeFlag) != 0 }.map { CGFloat($0.pixelWidth) }.max()
    }

    /// Size of the picture being drawn, e.g. "3840×2160".
    var drawnSize: String { "\(Int(view.metalLayer.drawableSize.width))×\(Int(view.metalLayer.drawableSize.height))" }

    func windowDidChangeScreen(_ notification: Notification) { updateDrawableSize() }
    func windowDidResize(_ notification: Notification) { updateDrawableSize() }
    func windowDidChangeBackingProperties(_ notification: Notification) { updateDrawableSize() }
    func windowDidExitFullScreen(_ notification: Notification) { updateDrawableSize() }

    func close() {
        closing = true
        displayLink?.invalidate()   // safe from any thread
        displayLink = nil
        renderThread?.cancel()
        renderThread = nil
        if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
        window.orderOut(nil)
        lock.withLock { queue.removeAll() }
        onScreen = nil
    }

    /// Text for the corner readout; nil hides it.
    func setStatsText(_ text: String?) {
        fpsLabel.isHidden = text == nil
        fpsLabel.stringValue = text.map { " \($0) " } ?? ""
    }

    func windowWillClose(_ notification: Notification) {
        if !closing { onClose?() }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        updateDrawableSize()
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    /// Refresh rate of the screen the output is on (60 on most external monitors, 120 on ProMotion).
    var refreshRate: Int { window.screen?.maximumFramesPerSecond ?? 60 }

    /// Schedule frames: (display time, BGRA buffer, capture time, generated or real). They can arrive out of order
    /// (a real frame may be queued while the previous interpolation is still running); the queue sorts them.
    func enqueue(_ batch: [(CFTimeInterval, CVPixelBuffer, CFTimeInterval, Bool)]) {
        let now = CACurrentMediaTime()
        let wake: Bool = lock.withLock {
            defer { waiting = false }
            queue.add(batch.map { Item(time: $0.0, buffer: $0.1, captured: $0.2, generated: $0.3, ready: now) }, refresh: refreshLength)
            return waiting
        }
        if wake { arrived.signal() }
    }

    /// The delay in three parts, in ms: planned by the engine, in line until its refresh, and from there to the screen.
    /// Plus how long before the refresh the drawing started on average. Call before takeAverageLatency.
    func takeDelayParts() -> (plan: Double, wait: Double, screen: Double, lead: Double) {
        lock.withLock {
            defer { planSum = 0; waitSum = 0; screenSum = 0; startSum = 0; startCount = 0 }
            let n = Double(max(latencyCount, 1)) / 1000
            return (planSum / n, waitSum / n, screenSum / n, startSum / Double(max(startCount, 1)) * 1000)
        }
    }

    /// Frames actually put on screen since the last call.
    func takeShownCount() -> Int {
        lock.withLock { defer { shownCount = 0 }; return shownCount }
    }

    /// Display refreshes since the last call (should match the screen's Hz).
    func takeTickCount() -> Int {
        lock.withLock { defer { tickCount = 0 }; return tickCount }
    }

    /// Refreshes the display link skipped (callback arrived a refresh or more late), and the longest
    /// wait for a drawable, since the last call.
    func takePacingStats() -> (Int, Double) {
        lock.withLock {
            defer { missedRefreshes = 0; maxDrawableWait = 0 }
            return (missedRefreshes, maxDrawableWait * 1000)
        }
    }

    /// Average time from capture until the screen really showed the frame, since the last call.
    func takeAverageLatency() -> Double {
        lock.withLock {
            defer { latencySum = 0; latencyCount = 0 }
            return latencyCount > 0 ? latencySum / Double(latencyCount) : 0
        }
    }

    /// Frames left out so far to shorten the line to the screen.
    var shortened: Int { lock.withLock { pacer.shortened } }

    /// Called with the time the screen really showed a frame.
    private func shown(_ item: Item, id: Int, planned: CFTimeInterval, at real: CFTimeInterval, refresh: Double) {
        guard real > 0 else { return }
        lock.withLock {
            latencySum += real - item.captured
            planSum += item.time - item.captured; waitSum += planned - item.time; screenSum += real - planned
            latencyCount += 1
            pacer.shown(id: id, planned: planned, real: real, refresh: refresh)
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let deadline = link.targetTimestamp
        let refresh = max(link.targetTimestamp - link.timestamp, 1.0 / 240)
        // Nothing due yet, but the next frame is being made: wait for it, up to the last moment that is still in time.
        // (1.3 always waited for that moment, and often found the graphics chip busy with the frame after.)
        let length = link.targetTimestamp - link.timestamp
        if length > 0.012, length < 0.05 {
            while true {
                let left: Double = lock.withLock {
                    let left = !_lateStart || queue.isDue(deadline) ? 0 : deadline - pacer.lead - CACurrentMediaTime()
                    waiting = left > 0
                    return left
                }
                if left <= 0 { break }
                _ = arrived.wait(timeout: .now() + left)
            }
        }
        let next: (Item, Int)? = lock.withLock {
            tickCount += 1
            if lastTickTarget > 0, deadline - lastTickTarget > refresh * 1.5 {
                missedRefreshes += Int(((deadline - lastTickTarget) / refresh).rounded()) - 1
            }
            lastTickTarget = deadline
            refreshLength = refresh
            let now = CACurrentMediaTime()
            // The line to the screen is a frame longer than it needs to be: leave one out (a generated one if possible).
            if _lateStart {
                if shortening == 0, pacer.shouldShorten(now: now, next: drawnID + 1) { shortening = 1 }
                if shortening > 0 {
                    if queue.leaveOutOne(deadline: deadline, orReal: shortening > 4) { shortening = 0; return nil }
                    shortening += 1
                }
            }
            guard let next = queue.next(deadline: deadline, refresh: refresh, now: now) else { return nil }
            shownCount += 1
            drawnID += 1
            startSum += deadline - now; startCount += 1
            return (next, drawnID)
        }
        guard let next else { return }
        draw(next.0, id: next.1, planned: deadline, refresh: refresh)
    }

    private func draw(_ item: Item, id: Int, planned: CFTimeInterval, refresh: Double) {
        let buffer = item.buffer
        let layer = view.metalLayer
        guard layer.drawableSize.width >= 1 else { return }   // size is kept up to date on the main thread

        guard let cache = textureCache else { return }
        var cvTex: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .bgra8Unorm,
                                                  CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &cvTex)
        guard let cvTex, let src = CVMetalTextureGetTexture(cvTex),
              let drawable = timedNextDrawable(layer),
              let cb = commandQueue.makeCommandBuffer(),
              scaler.encode(cb, from: src, to: drawable.texture, settings: picture) else { return }
        drawable.addPresentedHandler { [weak self] d in
            self?.shown(item, id: id, planned: planned, at: d.presentedTime, refresh: refresh)
        }
        cb.present(drawable)
        let keep = (buffer, cvTex)
        cb.addCompletedHandler { [weak self] done in
            _ = keep
            let ms = (done.gpuEndTime - done.gpuStartTime) * 1000
            self?.lock.withLock { self?.pictureMs = (self?.pictureMs ?? ms) * 0.95 + ms * 0.05 }
        }
        cb.commit()
        onScreen = buffer
    }

    private func timedNextDrawable(_ layer: CAMetalLayer) -> CAMetalDrawable? {
        let t0 = CACurrentMediaTime()
        let d = layer.nextDrawable()
        let waited = CACurrentMediaTime() - t0
        lock.withLock { maxDrawableWait = max(maxDrawableWait, waited) }
        return d
    }
}

/// A layer-hosting view backed by a CAMetalLayer.
final class MetalView: NSView {
    let metalLayer = CAMetalLayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = metalLayer
        wantsLayer = true
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override func makeBackingLayer() -> CALayer { metalLayer }
}
