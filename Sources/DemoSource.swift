// Added for Capture120 (2026-12-16): plays a saved picture as if it came from the capture card, so the
// whole app can be tested without the card. A 30 fps "game" (slow pan) sent as 60 fps, every frame twice.
import AppKit
import CoreImage
import CoreMedia
import CoreVideo

final class DemoSource: FrameSource {
    let width = 1920, height = 1080, name = "Demo picture", mustCopyFrames = false
    private var timer: DispatchSourceTimer?
    private var frames: [CVPixelBuffer] = []

    init?(picture path: String) {
        guard let image = CIImage(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        let context = CIContext()
        let zoom = image.transformed(by: CGAffineTransform(scaleX: 2200 / image.extent.width, y: 2200 / image.extent.width))
        for i in 0..<30 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &buffer)
            guard let buffer else { return nil }
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            context.render(zoom.transformed(by: CGAffineTransform(translationX: -CGFloat(i * 9), y: -60)), to: buffer,
                           bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            frames.append(buffer)
        }
    }

    func start(queue: DispatchQueue, handler: @escaping (CVPixelBuffer, CMTime) -> Void) async throws {
        var n = 0
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: 1.0 / 60, leeway: .microseconds(200))
        t.setEventHandler { [frames] in
            let i = (n / 2) % 58                       // there and back again
            handler(frames[i < 30 ? i : 58 - i], CMClockGetTime(CMClockGetHostTimeClock()))
            n += 1
        }
        t.resume()
        timer = t
    }

    func stop() { timer?.cancel(); timer = nil }
}
