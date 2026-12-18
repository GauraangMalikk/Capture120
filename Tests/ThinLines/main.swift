// Measuring tool, not a pass/fail test (1.6): a palm (5 px trunk, 2 px fronds) moving faster than sky and hills behind it.
// swiftc -O Sources/Interpolator.swift Sources/MetalInterpolator.swift Sources/ResolutionDetector.swift Tests/ThinLines/main.swift -o build/tests/thin && build/tests/thin <out dir>
// Thin lines (a palm against the sky and hills) moving faster than the background: does the in-between frame keep them whole?
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

let W = 1920, H = 1080
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
func noise(_ w: Int, _ h: Int, seed: UInt64) -> [Double] {
    var state = seed
    func rand() -> Double { state = state &* 6364136223846793005 &+ 1442695040888963407; return Double(state >> 11) / Double(1 << 53) }
    var img = [Double](repeating: 0, count: w * h)
    for (cell, amp) in [(160, 60.0), (40, 40.0), (10, 25.0), (3, 12.0)] {
        let gw = w / cell + 2, gh = h / cell + 2, grid = (0..<(gw * gh)).map { _ in rand() }
        for y in 0..<h { for x in 0..<w {
            let fx = Double(x) / Double(cell), fy = Double(y) / Double(cell), ix = Int(fx), iy = Int(fy), tx = fx - Double(ix), ty = fy - Double(iy)
            let a = grid[iy * gw + ix], b = grid[iy * gw + ix + 1], c = grid[(iy + 1) * gw + ix], d = grid[(iy + 1) * gw + ix + 1]
            img[y * w + x] += amp * ((a * (1 - tx) + b * tx) * (1 - ty) + (c * (1 - tx) + d * tx) * ty)
        } }
    }
    return img
}
let hills = noise(W + 400, H, seed: 7)
/// Background at camera offset `bx` (sky gradient above a horizon, textured hills below), the palm at `px`.
func frame(bx: Double, px: Double, sky: Bool) -> [Double] {
    var img = [Double](repeating: 0, count: W * H)
    for y in 0..<H { for x in 0..<W {
        let sx = Double(x) + bx, i0 = Int(sx), t = sx - Double(i0)
        let tex = hills[y * (W + 400) + i0] * (1 - t) + hills[y * (W + 400) + i0 + 1] * t
        img[y * W + x] = (sky && y < 560) ? 215 - Double(y) * 0.06 : 30 + tex
    } }
    var cov = [Double](repeating: 0, count: W * H)
    func stamp(_ cx: Double, _ cy: Double, _ r: Double) {
        guard cx > -r - 2, cx < Double(W) + r + 2, cy > -r - 2, cy < Double(H) + r + 2 else { return }
        for y in max(0, Int(cy - r - 2))...min(H - 1, Int(cy + r + 2)) { for x in max(0, Int(cx - r - 2))...min(W - 1, Int(cx + r + 2)) {
            let d = ((Double(x) + 0.5 - cx) * (Double(x) + 0.5 - cx) + (Double(y) + 0.5 - cy) * (Double(y) + 0.5 - cy)).squareRoot()
            cov[y * W + x] = max(cov[y * W + x], min(1, max(0, r + 0.5 - d)))
        } }
    }
    let top = (x: px + 30 * sin(1.2), y: 300.0)
    var y = 300.0; while y < 1000 { stamp(px + 30 * sin((1000 - y) / 700 * 1.2), y, 2.5); y += 0.5 }   // trunk, 5 px
    for k in 0..<9 {                                                                                   // fronds, 2 px, drooping
        let a = Double.pi * (0.1 + 0.8 * Double(k) / 8), L = 190.0
        var s = 0.0; while s <= 1 { stamp(top.x + cos(a) * L * s, top.y - sin(a) * L * s * 0.6 + 140 * s * s, 1.0); s += 0.002 }
    }
    for i in 0..<(W * H) { img[i] = img[i] * (1 - cov[i]) + 35 * cov[i] }
    return img
}
func buffer(_ img: [Double]) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, W, H, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &pb)
    let b = pb!; CVPixelBufferLockBaseAddress(b, [])
    let yp = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self), ys = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    for r in 0..<H { for c in 0..<W { yp[r * ys + c] = UInt8(max(16, min(235, img[r * W + c].rounded()))) } }
    memset(CVPixelBufferGetBaseAddressOfPlane(b, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(b, 1) * H / 2)
    CVPixelBufferUnlockBaseAddress(b, []); return b
}
func luma(_ pb: CVPixelBuffer) -> [Double] {
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let p = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self), st = CVPixelBufferGetBytesPerRow(pb)
    return (0..<(W * H)).map { i in Double(p[(i / W) * st + (i % W) * 4 + 1]) * 219 / 255 + 16 }
}
func save(_ rows: [[Double]], x0: Int, y0: Int, w: Int, h: Int, to path: String) {
    let n = rows.count; var px = [UInt8](repeating: 0, count: w * n * h)
    for (k, img) in rows.enumerated() { for y in 0..<h { for x in 0..<w { px[y * w * n + k * w + x] = UInt8(max(0, min(255, img[(y0 + y) * W + x0 + x]))) } } }
    let ctx = CGContext(data: &px, width: w * n, height: h, bitsPerComponent: 8, bytesPerRow: w * n, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
    let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, ctx.makeImage()!, nil); CGImageDestinationFinalize(d)
}
let interp: FrameInterpolating = CommandLine.arguments.count > 2 && CommandLine.arguments[2] == "apple" ? try Interpolator(width: W, height: H, multiplier: 2) : try MetalInterpolator(width: W, height: H, multiplier: 2)
for (name, fg, bg, sky) in [("slow, sky", 16.0, 6.0, true), ("medium, sky", 36.0, 12.0, true), ("fast, sky", 72.0, 24.0, true), ("medium, hills", 36.0, 12.0, false), ("fast, hills", 72.0, 24.0, false)] {
    let a = frame(bx: 0, px: 900, sky: sky), c = frame(bx: bg, px: 900 - fg, sky: sky), truth = frame(bx: bg / 2, px: 900 - fg / 2, sky: sky)
    // warm up twice (history), then the frame we judge
    var mid: CVPixelBuffer?
    for _ in 0..<2 {
        let sem = DispatchSemaphore(value: 0)
        interp.interpolate(previous: buffer(a), previousPTS: CMTime(value: 0, timescale: 30), current: buffer(c), currentPTS: CMTime(value: 1, timescale: 30), count: 1) { r in
            if case let .success(f) = r { mid = f.first }; sem.signal() }
        sem.wait()
    }
    guard let mid else { print("\(name): no frame"); continue }
    let gen = luma(mid)
    // judge only near the palm (within 8 px of it in the true middle frame), where the trouble would be
    let base = frame(bx: bg / 2, px: -10_000, sky: sky)
    var mask = [Bool](repeating: false, count: W * H)
    for i in 0..<(W * H) where abs(truth[i] - base[i]) > 8 { let y = i / W, x = i % W
        for yy in max(0, y - 8)...min(H - 1, y + 8) { for xx in stride(from: max(0, x - 8), through: min(W - 1, x + 8), by: 4) { mask[yy * W + xx] = true } } }
    func psnr(_ img: [Double]) -> Double { var s = 0.0, n = 0.0; for i in 0..<(W * H) where mask[i] { s += (img[i] - truth[i]) * (img[i] - truth[i]); n += 1 }; return 10 * log10(255 * 255 / max(s / n, 1e-9)) }
    var bad = 0, all = 0; for i in 0..<(W * H) where mask[i] { all += 1; if abs(gen[i] - truth[i]) > 40 { bad += 1 } }
    let blend = zip(a, c).map { ($0 + $1) / 2 }
    print(String(format: "%-14@ near the palm: %.1f dB (blend %.1f, repeat %.1f), clearly wrong pixels %.2f %%", name as NSString, psnr(gen), psnr(blend), psnr(a), 100 * Double(bad) / Double(all)))
    let diff = zip(gen, truth).map { 128 + 2 * ($0 - $1) }
    save([truth, gen, diff], x0: 650, y0: 140, w: 520, h: 640, to: "\(out)/\(name.replacingOccurrences(of: ", ", with: "-").replacingOccurrences(of: " ", with: "")).png")
}
