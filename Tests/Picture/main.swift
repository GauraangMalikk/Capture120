// Runs the picture stage on PNG frames without a window or a capture card.
//   picture <in.png> <out.png> <width> <height> <enhanced 0|1> <sharpness> <smoothing>
import AppKit
import Metal
import MetalKit

let a = CommandLine.arguments
let device = MTLCreateSystemDefaultDevice()!, queue = device.makeCommandQueue()!
let src = try MTKTextureLoader(device: device).newTexture(URL: URL(fileURLWithPath: a[1]),
    options: [.SRGB: false, .textureUsage: MTLTextureUsage.shaderRead.rawValue])
let w = Int(a[3])!, h = Int(a[4])!
let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
d.usage = [.shaderRead, .shaderWrite]; d.storageMode = .shared
let out = device.makeTexture(descriptor: d)!
let scaler = try PictureScaler(device: device)
let settings = PictureSettings(enhanced: a[5] == "1", sharpness: Float(a[6])!, smoothing: Float(a[7])!)
var times: [Double] = []
for _ in 0..<20 {
    let cb = queue.makeCommandBuffer()!
    guard scaler.encode(cb, from: src, to: out, settings: settings) else { fatalError("encode failed") }
    cb.commit(); cb.waitUntilCompleted()
    if let e = cb.error { fatalError("\(e)") }
    times.append((cb.gpuEndTime - cb.gpuStartTime) * 1000)
}
var px = [UInt8](repeating: 0, count: w * h * 4)
out.getBytes(&px, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
for i in stride(from: 0, to: px.count, by: 4) { px.swapAt(i, i + 2) }
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: w * 4, bitsPerPixel: 32)!
memcpy(rep.bitmapData!, px, px.count)
try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: a[2]))
print(String(format: "%.2f ms GPU (median of 20, worst %.2f)", times.sorted()[10], times.max()!))
