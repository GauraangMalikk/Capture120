// Draws the Capture120 icon (1024×1024 PNG) and builds Assets/AppIcon.icns with iconutil.
// Usage: swift scripts/make-icon.swift   (run from the repository root)
// A black tile like the other Dock icons, with a white "play" arrow and two fading copies behind it:
// one picture moving smoothly, the in-between frames this app makes. Drawn with shapes only (no fonts).
import AppKit
import CoreGraphics
import Foundation

let size: CGFloat = 1024
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.displayP3)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func gray(_ v: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: v, green: v, blue: v, alpha: a) }

// macOS icon body: 824 pt square on the 1024 canvas, rounded corners.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: gray(0, 0.45))
ctx.addPath(bodyPath); ctx.setFillColor(gray(0.02)); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(bodyPath); ctx.clip()
let tile = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                      colors: [gray(0.17), gray(0.02)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(tile, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

// A play arrow with rounded corners, pointing right, its tip at `tipX`.
func arrow(tipX: CGFloat) -> CGPath {
    let h: CGFloat = 400, w: CGFloat = 340, r: CGFloat = 46
    let a = CGPoint(x: tipX - w, y: 512 + h / 2), b = CGPoint(x: tipX, y: 512), c = CGPoint(x: tipX - w, y: 512 - h / 2)
    let p = CGMutablePath()
    p.move(to: CGPoint(x: (a.x + c.x) / 2, y: (a.y + c.y) / 2))
    p.addArc(tangent1End: a, tangent2End: b, radius: r)
    p.addArc(tangent1End: b, tangent2End: c, radius: r)
    p.addArc(tangent1End: c, tangent2End: a, radius: r)
    p.closeSubpath()
    return p
}
// Back to front: two fading copies (the frames in between), then the solid arrow.
for (tip, alpha) in [(CGFloat(600), CGFloat(0.16)), (680, 0.38), (790, 1.0)] {
    ctx.addPath(arrow(tipX: tip)); ctx.setFillColor(gray(1, alpha)); ctx.fillPath()
}
ctx.restoreGState()

// Write the master PNG, then the iconset and .icns.
let image = ctx.makeImage()!
let assets = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Assets")
func writePNG(_ img: CGImage, _ url: URL) {
    try! NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])!.write(to: url)
}
writePNG(image, assets.appendingPathComponent("AppIcon-1024.png"))
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = base * scale
        let c = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.interpolationQuality = .high
        c.draw(image, in: CGRect(x: 0, y: 0, width: px, height: px))
        writePNG(c.makeImage()!, iconset.appendingPathComponent("icon_\(base)x\(base)\(scale == 2 ? "@2x" : "").png"))
    }
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", assets.appendingPathComponent("AppIcon.icns").path]
try! p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "Wrote Assets/AppIcon-1024.png and Assets/AppIcon.icns" : "iconutil failed")
