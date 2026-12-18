import CoreMedia
import CoreVideo
import Metal
import VideoToolbox

/// Fast frame generation written as Metal compute shaders (no ML model):
///  1. luma pyramids of both frames (1/2 … 1/16 resolution),
///  2. coarse-to-fine *bilateral* block matching: for each 8×8 block of the in-between frame, find
///     the motion v that best matches frame A at p − v/2 with frame B at p + v/2 (so every output
///     pixel has a vector, no holes), smoothed with a vector median at each level,
///  3. per output pixel, pick the best of a few candidate vectors (smooth field, the 4 nearest
///     blocks, or "not moving" for static HUD) using a 3×3 patch match, then blend A and B along
///     that path and convert straight to BGRA for display.
final class MetalInterpolator: FrameInterpolating {
    let width: Int
    let height: Int
    let multiplier: Int

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let downsamplePSO, searchPSO, medianPSO, cameraPSO, lightPSO, judgePSO, refinePSO, spreadPSO, cleanPSO, stillPSO, selectPSO, synthPSO, convertPSO: MTLComputePipelineState
    private var textureCache: CVMetalTextureCache?
    private let sourcePool: CVPixelBufferPool
    private let outputPool: CVPixelBufferPool
    private var copySession: VTPixelTransferSession?

    private struct Level { let width: Int; let height: Int; let blocksX: Int; let blocksY: Int }
    private let levels: [Level]                 // index 0 = full res … last = coarsest
    private let pyramidA: [MTLTexture]          // levels 1…n (level 0 is the Y plane itself)
    private let pyramidB: [MTLTexture]
    private let vectors: [MTLTexture]           // per level 1…n, rg32Float, full-res pixel units
    private let vectorsTemp: [MTLTexture]
    private let refined, refinedTemp: MTLTexture   // full-res field, one vector per 8×8 px, quarter-pixel steps
    private let still: MTLTexture               // per pixel: for how many frames it hasn't changed (the on-screen display)
    private var lastCurrent = CMTime.invalid    // to notice gaps, after which `still` starts over
    /// How much the spread of light and dark changed in the last finished pair (0-1); above `cutLimit` it's a scene cut.
    private(set) var lastLightChange = 0.0
    static let cutLimit: Float = 0.12
    private let selected: MTLTexture            // per-pixel vector at half resolution
    private let finestLevel = 1                 // motion field resolution: 16×16 px blocks
    private let blockSize = 8

    static var isSupported: Bool { MTLCreateSystemDefaultDevice() != nil }

    /// Brightness/saturation applied when converting to RGB (both real and generated frames).
    var color: ColorAdjust {
        get { colorLock.withLock { _color } }
        set { colorLock.withLock { _color = newValue } }
    }
    private var _color = ColorAdjust()
    private let colorLock = NSLock()

    init(width: Int, height: Int, multiplier: Int) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw FrameGenError.process("Metal isn't available.")
        }
        self.device = device
        self.queue = queue
        self.width = width
        self.height = height
        self.multiplier = multiplier

        let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        func pso(_ name: String) throws -> MTLComputePipelineState {
            try device.makeComputePipelineState(function: library.makeFunction(name: name)!)
        }
        downsamplePSO = try pso("downsample")
        searchPSO = try pso("motionSearch")
        medianPSO = try pso("vectorMedian")
        refinePSO = try pso("refineField")
        cleanPSO = try pso("cleanField")
        spreadPSO = try pso("spreadField")
        cameraPSO = try pso("wholeCamera")
        lightPSO = try pso("spreadOfLight")
        judgePSO = try pso("judgeCut")
        stillPSO = try pso("updateStill")
        selectPSO = try pso("selectVectors")
        synthPSO = try pso("synthesize")
        convertPSO = try pso("convert")
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)

        // Pyramid down to roughly 120 px wide.
        var lv: [Level] = []
        var w = width, h = height
        while true {
            lv.append(Level(width: w, height: h, blocksX: (w + 7) / 8, blocksY: (h + 7) / 8))
            if w <= 128 || lv.count == 6 { break }
            w = (w + 1) / 2
            h = (h + 1) / 2
        }
        levels = lv

        func tex(_ w: Int, _ h: Int, _ f: MTLPixelFormat) -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            return device.makeTexture(descriptor: d)!
        }
        pyramidA = lv.dropFirst().map { tex($0.width, $0.height, .r16Float) }
        pyramidB = lv.dropFirst().map { tex($0.width, $0.height, .r16Float) }
        vectors = lv.dropFirst().map { tex($0.blocksX, $0.blocksY, .rg32Float) }
        vectorsTemp = lv.dropFirst().map { tex($0.blocksX, $0.blocksY, .rg32Float) }
        refined = tex(lv[0].blocksX, lv[0].blocksY, .rg32Float)
        refinedTemp = tex(lv[0].blocksX, lv[0].blocksY, .rg32Float)
        still = tex(width, height, .r8Unorm)
        selected = tex(lv[1].width, lv[1].height, .rg16Float)

        func pool(_ format: OSType) throws -> CVPixelBufferPool {
            var p: CVPixelBufferPool?
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 8] as CFDictionary,
                                    attrs as CFDictionary, &p)
            guard let p else { throw FrameGenError.poolFailed }
            return p
        }
        sourcePool = try pool(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        outputPool = try pool(kCVPixelFormatType_32BGRA)
    }

    // MARK: - FrameInterpolating

    func prepare(_ buffer: CVPixelBuffer, forceCopy: Bool) -> CVPixelBuffer? {
        let usable = !forceCopy
            && CVPixelBufferGetWidth(buffer) == width && CVPixelBufferGetHeight(buffer) == height
            && CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            && CVPixelBufferGetIOSurface(buffer) != nil
        if usable { return buffer }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, sourcePool, &out)
        guard let out else { return nil }
        if copySession == nil { VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &copySession) }
        guard let copySession, VTPixelTransferSessionTransferImage(copySession, from: buffer, to: out) == noErr else { return nil }
        CVBufferPropagateAttachments(buffer, out)
        return out
    }

    /// Converts a real frame with the same shader math as generated frames, so colours match exactly.
    func display(_ buffer: CVPixelBuffer) -> CVPixelBuffer? {
        if CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA { return buffer }
        guard let (y, c, keepIn) = planes(buffer), let (out, outTex, keepOut) = makeOutput(),
              let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return nil }
        enc.setComputePipelineState(convertPSO)
        var colorParams = color
        enc.setBytes(&colorParams, length: MemoryLayout<ColorAdjust>.stride, index: 1)
        enc.setTexture(y, index: 0)
        enc.setTexture(c, index: 1)
        enc.setTexture(outTex, index: 2)
        dispatch(enc, convertPSO, width, height)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        _ = (keepIn, keepOut)
        return out
    }

    /// Each extra in-between frame costs only the per-pixel passes (~1 ms at 1080p).
    let maxGenerated = 5

    func interpolate(previous: CVPixelBuffer, previousPTS: CMTime, current: CVPixelBuffer, currentPTS: CMTime,
                     count: Int, completion: @escaping (Result<[CVPixelBuffer], Error>) -> Void) {
        let count = min(max(count, 1), maxGenerated)
        guard let (ay, ac, keepA) = planes(previous), let (by, bc, keepB) = planes(current),
              let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder()
        else { completion(.failure(FrameGenError.process("Couldn't map frames to Metal."))); return }

        // 1. Pyramids.
        enc.setComputePipelineState(downsamplePSO)
        for (pyr, src) in [(pyramidA, ay), (pyramidB, by)] {
            var input: MTLTexture = src
            for (i, t) in pyr.enumerated() {
                enc.setTexture(input, index: 0)
                enc.setTexture(t, index: 1)
                dispatch(enc, downsamplePSO, levels[i + 1].width, levels[i + 1].height)
                input = t
            }
        }

        // 2. Coarse-to-fine bilateral block matching, median-smoothed at every level.
        let coarsest = levels.count - 1
        for l in stride(from: coarsest, through: finestLevel, by: -1) {
            let lv = levels[l]
            var p = SearchParams(blocksX: UInt32(lv.blocksX), blocksY: UInt32(lv.blocksY),
                                 priorBlocksX: l < coarsest ? UInt32(levels[l + 1].blocksX) : 0,
                                 priorBlocksY: l < coarsest ? UInt32(levels[l + 1].blocksY) : 0,
                                 scale: Float(1 << l), radius: l == coarsest ? 24 : (l == finestLevel ? 1 : (l == coarsest - 1 ? 3 : 2)),
                                 hasPrior: l < coarsest ? 1 : 0, lambda: l == coarsest ? 0.0004 : 0.002)
            enc.setComputePipelineState(searchPSO)
            enc.setTexture(pyramidA[l - 1], index: 0)
            enc.setTexture(pyramidB[l - 1], index: 1)
            enc.setTexture(l < coarsest ? vectors[l] : vectors[l - 1], index: 2)   // prior (coarser) field
            enc.setTexture(vectorsTemp[l - 1], index: 3)
            enc.setBytes(&p, length: MemoryLayout<SearchParams>.stride, index: 0)
            // One threadgroup per block; its threads split the candidate vectors between them.
            enc.dispatchThreadgroups(MTLSize(width: lv.blocksX, height: lv.blocksY, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: Self.searchThreads, height: 1, depth: 1))

            enc.setComputePipelineState(medianPSO)
            enc.setTexture(vectorsTemp[l - 1], index: 0)
            enc.setTexture(vectors[l - 1], index: 1)
            dispatch(enc, medianPSO, lv.blocksX, lv.blocksY)
        }

        // 2a. (Capture120) Has the picture cut to another scene? Then nothing in between exists.
        guard let cut = device.makeBuffer(length: 66 * 4, options: .storageModeShared),
              let camera = device.makeBuffer(length: 16, options: .storageModeShared) else {
            enc.endEncoding(); completion(.failure(FrameGenError.poolFailed)); return
        }
        memset(cut.contents(), 0, 66 * 4)
        let small = min(3, levels.count - 1)
        var limit = Self.cutLimit, scale = Float(1 << small)
        enc.setComputePipelineState(cameraPSO)
        enc.setTexture(vectors[small - 1], index: 0)
        enc.setBuffer(camera, offset: 0, index: 0)
        dispatch(enc, cameraPSO, 1, 1)
        enc.setComputePipelineState(lightPSO)
        enc.setTexture(pyramidA[small - 1], index: 0); enc.setTexture(pyramidB[small - 1], index: 1)
        enc.setBuffer(cut, offset: 0, index: 0)
        enc.setBuffer(camera, offset: 0, index: 1)
        enc.setBytes(&scale, length: 4, index: 2)
        dispatch(enc, lightPSO, levels[small].width, levels[small].height)
        enc.setComputePipelineState(judgePSO)
        enc.setBytes(&limit, length: 4, index: 1)
        dispatch(enc, judgePSO, 1, 1)

        // 2b. (Capture120) Finish at full resolution: half-size blocks, quarter-pixel steps. The half-res
        //     search alone was only exact to 2 px, which smeared detail in camera turns.
        let wide = min(3, coarsest)
        enc.setComputePipelineState(refinePSO)
        enc.setTexture(ay, index: 0); enc.setTexture(by, index: 1)
        enc.setTexture(vectors[finestLevel - 1], index: 2)
        enc.setTexture(vectors[wide - 1], index: 3)
        enc.setTexture(refinedTemp, index: 4)
        dispatch(enc, refinePSO, levels[0].blocksX, levels[0].blocksY)
        // Good movement spreads to neighbours that had settled on a chance match (sky through a pole).
        enc.setComputePipelineState(spreadPSO)
        enc.setTexture(ay, index: 2); enc.setTexture(by, index: 3)
        for (from, to, step) in [(refinedTemp, refined, Int32(3)), (refined, refinedTemp, Int32(1))] {
            var step = step
            enc.setTexture(from, index: 0); enc.setTexture(to, index: 1)
            enc.setBytes(&step, length: 4, index: 0)
            dispatch(enc, spreadPSO, levels[0].blocksX, levels[0].blocksY)
        }
        enc.setComputePipelineState(medianPSO)
        enc.setTexture(refinedTemp, index: 0)
        enc.setTexture(refined, index: 1)
        dispatch(enc, medianPSO, levels[0].blocksX, levels[0].blocksY)
        // Beside a car in front, blocks have no true match and grab any dark patch: give those the background's motion.
        enc.setComputePipelineState(cleanPSO)
        enc.setTexture(vectors[wide - 1], index: 1)
        enc.setTexture(ay, index: 3); enc.setTexture(by, index: 4)
        for (from, to) in [(refined, refinedTemp), (refinedTemp, refined)] {      // twice: the first pass corrects what the second looks at
            enc.setTexture(from, index: 0); enc.setTexture(to, index: 2)
            dispatch(enc, cleanPSO, levels[0].blocksX, levels[0].blocksY)
        }

        // 2c. (Capture120) Remember which pixels stand still while the rest moves: map, text, crosshair.
        var startOver: Int32 = lastCurrent.isValid && CMTimeCompare(lastCurrent, previousPTS) == 0 ? 0 : 1
        lastCurrent = currentPTS
        enc.setComputePipelineState(stillPSO)
        enc.setTexture(ay, index: 0); enc.setTexture(by, index: 1); enc.setTexture(still, index: 2)
        enc.setBytes(&startOver, length: 4, index: 0)
        dispatch(enc, stillPSO, width, height)

        // 3. One output per in-between phase.
        var outputs: [CVPixelBuffer] = []
        var keepOut: [Any] = []
        let fine = levels[0]
        for k in 1...count {
            guard let (out, outTex, keep) = makeOutput() else { continue }
            outputs.append(out)
            keepOut.append(keep)
            var p = SynthParams(t: Float(k) / Float(count + 1), blockSize: Float(blockSize),
                                blocksX: Int32(fine.blocksX), blocksY: Int32(fine.blocksY), errThreshold: 0.12)
            enc.setComputePipelineState(selectPSO)
            enc.setTexture(pyramidA[0], index: 0)
            enc.setTexture(pyramidB[0], index: 1)
            enc.setTexture(refined, index: 2)
            enc.setTexture(selected, index: 3)
            enc.setTexture(vectors[wide - 1], index: 4)
            enc.setBytes(&p, length: MemoryLayout<SynthParams>.stride, index: 0)
            dispatch(enc, selectPSO, levels[1].width, levels[1].height)

            enc.setComputePipelineState(synthPSO)
            var colorParams = color
            enc.setBytes(&colorParams, length: MemoryLayout<ColorAdjust>.stride, index: 1)
            enc.setTexture(ay, index: 0); enc.setTexture(ac, index: 1)
            enc.setTexture(by, index: 2); enc.setTexture(bc, index: 3)
            enc.setTexture(selected, index: 4)
            enc.setTexture(outTex, index: 5)
            enc.setTexture(still, index: 6)
            enc.setTexture(refined, index: 7)
            enc.setBuffer(cut, offset: 0, index: 2)
            enc.setBytes(&p, length: MemoryLayout<SynthParams>.stride, index: 0)
            dispatch(enc, synthPSO, width, height)
        }
        enc.endEncoding()
        cb.addCompletedHandler { [weak self] cb in
            _ = (keepA, keepB, keepOut)
            self?.lastLightChange = Double(cut.contents().load(fromByteOffset: 4, as: UInt32.self)) / 10000
            if let error = cb.error { completion(.failure(error)) } else { completion(.success(outputs)) }
        }
        cb.commit()
    }

    // MARK: - Helpers

    private static let searchThreads = 128

    private struct SearchParams {
        var blocksX, blocksY, priorBlocksX, priorBlocksY: UInt32
        var scale: Float
        var radius: Int32
        var hasPrior: Int32
        var lambda: Float
    }

    private struct SynthParams {
        var t: Float
        var blockSize: Float
        var blocksX, blocksY: Int32
        var errThreshold: Float
    }

    private func planes(_ buffer: CVPixelBuffer) -> (MTLTexture, MTLTexture, [CVMetalTexture])? {
        guard let cache = textureCache else { return nil }
        var y: CVMetalTexture?, c: CVMetalTexture?
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0), h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .r8Unorm, w, h, 0, &y)
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .rg8Unorm,
                                                  CVPixelBufferGetWidthOfPlane(buffer, 1), CVPixelBufferGetHeightOfPlane(buffer, 1), 1, &c)
        guard let y, let c, let yt = CVMetalTextureGetTexture(y), let ct = CVMetalTextureGetTexture(c) else { return nil }
        return (yt, ct, [y, c])
    }

    private func makeOutput() -> (CVPixelBuffer, MTLTexture, CVMetalTexture)? {
        guard let cache = textureCache else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, outputPool, &out)
        guard let out else { return nil }
        var t: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, out, nil, .bgra8Unorm, width, height, 0, &t)
        guard let t, let tex = CVMetalTextureGetTexture(t) else { return nil }
        return (out, tex, t)
    }

    private func dispatch(_ enc: MTLComputeCommandEncoder, _ pso: MTLComputePipelineState, _ w: Int, _ h: Int) {
        let tw = pso.threadExecutionWidth
        let th = max(1, pso.maxTotalThreadsPerThreadgroup / tw)
        enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: tw, height: min(th, 8), depth: 1))
    }

    // MARK: - Shaders

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    // (Capture120 1.4) Tuned on frames recorded from the game (fast turns on foot and on a bike, in the dark and in the sun).
    #define EMPTY 0.25          // extra cost of a match with nothing to see in it (full-res blocks) ...
    #define FLATBELOW 0.15      // ... below this contrast
    #define EMPTYS 0.25         // the same for the coarse search
    #define FLATS 0.12
    #define EMPTYP 0.6          // ... and per pixel
    #define FLATP 0.04
    #define SMOOTH 0.0008       // a block likes to move with its neighbours
    #define BMARGIN 0.06        // blocks: how close a second movement must come to be compared
    #define BTRUST 1.0
    #define MARGIN 0.8          // pixels: the same
    #define TRUST 1.5
    #define REACH 4             // soft edges: how far the neighbours are, in half-res pixels
    #define AGREE 12.0          // ... and how much it counts that their two frames match

    constexpr sampler lin(coord::pixel, filter::linear, address::clamp_to_edge);

    // (Capture120) Inside the picture, leaving out the outermost 4 px (some consoles and cards draw a dark line there).
    static bool inside(float2 p, float2 size) { return all(p >= 4.0) && all(p <= size - 4.0); }
    constant float neutral = 0.03;       // cost per sample when one side is outside the picture

    // 2× box downsample (bilinear sample at the shared corner of 4 texels = their average).
    kernel void downsample(texture2d<float, access::sample> src [[texture(0)]],
                           texture2d<float, access::write> dst [[texture(1)]],
                           uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        dst.write(float4(src.sample(lin, float2(gid) * 2.0 + 1.0).r), gid);
    }

    struct SearchParams { uint blocksX, blocksY, priorBlocksX, priorBlocksY; float scale; int radius; int hasPrior; float lambda; };

    // Mean absolute luma difference of an 8×8 block, A sampled at p − v/2 and B at p + v/2.
    static float blockCost(texture2d<float, access::sample> a, texture2d<float, access::sample> b, float2 origin, float2 v) {
        float s = 0, s1 = 0, s2 = 0, n = 0.01;
        float2 h = 0.5 * v, size = float2(a.get_width(), a.get_height());
        bool safe = all(origin - 2.0 - fabs(h) >= 0) && all(origin + 11.0 + fabs(h) <= size);
        for (int y = 0; y < 8; y += 1) {
            for (int x = 0; x < 8; x += 1) {
                float2 p = origin + float2(x, y) * 1.7 - 1.45;
                if (safe || (all(p - h >= 0) && all(p + h >= 0) && all(p - h <= size) && all(p + h <= size))) {
                    float ya = a.sample(lin, p - h).r, yb = b.sample(lin, p + h).r;
                    s += fabs(ya - yb); s1 += ya; s2 += ya * ya; n += 1.0;
                } else s += neutral;
            }
        }
        float m = s1 / n; return s * (1.0 / 64.0) + EMPTYS * max(0.0, FLATS - sqrt(max(0.0, s2 / n - m * m)));
    }

    #define SEARCH_THREADS 128

    kernel void motionSearch(texture2d<float, access::sample> a [[texture(0)]],
                             texture2d<float, access::sample> b [[texture(1)]],
                             texture2d<float, access::read> prior [[texture(2)]],
                             texture2d<float, access::write> dst [[texture(3)]],
                             constant SearchParams& P [[buffer(0)]],
                             uint2 block [[threadgroup_position_in_grid]],
                             uint tid [[thread_index_in_threadgroup]]) {
        threadgroup float bestCost[SEARCH_THREADS];
        threadgroup float2 bestVec[SEARCH_THREADS];
        float2 origin = float2(block) * 8.0;

        // Candidates (in this level's pixels): zero, plus the coarser field at this block and its neighbours.
        float2 cands[6];
        int n = 0;
        cands[n++] = float2(0);
        float2 pred = float2(0);
        if (P.hasPrior) {
            int2 pb = int2(block / 2);
            int2 maxB = int2(P.priorBlocksX - 1, P.priorBlocksY - 1);
            pred = prior.read(uint2(clamp(pb, int2(0), maxB))).xy / P.scale;
            cands[n++] = pred;
            cands[n++] = prior.read(uint2(clamp(pb + int2(1, 0), int2(0), maxB))).xy / P.scale;
            cands[n++] = prior.read(uint2(clamp(pb - int2(1, 0), int2(0), maxB))).xy / P.scale;
            cands[n++] = prior.read(uint2(clamp(pb + int2(0, 1), int2(0), maxB))).xy / P.scale;
            cands[n++] = prior.read(uint2(clamp(pb - int2(0, 1), int2(0), maxB))).xy / P.scale;
        }

        // Each thread tests every SEARCH_THREADS-th (candidate, offset) pair.
        int side = 2 * P.radius + 1;
        int rows = P.hasPrior ? side : P.radius + 1;        // the widest step looks twice as far sideways as up/down
        int perCand = side * rows;
        int total = n * perCand;
        float best = 1e9;
        float2 bestV = float2(0);
        for (int i = int(tid); i < total; i += SEARCH_THREADS) {
            int c = i / perCand, o = i % perCand;
            float2 v = round(cands[c]) + float2(o % side - P.radius, o / side - rows / 2);
            float cost = blockCost(a, b, origin, v) + P.lambda * length(v - pred);
            if (all(v == 0)) cost -= 0.0005;   // tie-break toward "not moving"
            if (cost < best) { best = cost; bestV = v; }
        }
        bestCost[tid] = best;
        bestVec[tid] = bestV;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint stride = SEARCH_THREADS / 2; stride > 0; stride /= 2) {
            if (tid < stride && bestCost[tid + stride] < bestCost[tid]) {
                bestCost[tid] = bestCost[tid + stride];
                bestVec[tid] = bestVec[tid + stride];
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        if (tid == 0 && block.x < P.blocksX && block.y < P.blocksY) dst.write(float4(bestVec[0] * P.scale, 0, 0), block);
    }

    // (Capture120) Scene cuts, 1: how the camera moved between the two frames, as one vector (the wide field's most typical one).
    kernel void wholeCamera(texture2d<float, access::read> wide [[texture(0)]],
                            device float2* camera [[buffer(0)]],
                            uint gid [[thread_position_in_grid]]) {
        if (gid > 0) return;
        float2 v[49], n = float2(wide.get_width(), wide.get_height());
        for (int i = 0; i < 49; i++) v[i] = wide.read(uint2((0.1 + 0.8 * float2(i % 7, i / 7) / 6.0) * (n - 1.0) + 0.5)).xy;
        float best = 1e9;
        for (int i = 0; i < 49; i++) {
            float sum = 0.0;
            for (int j = 0; j < 49; j++) sum += distance(v[i], v[j]);
            if (sum < best) { best = sum; camera[0] = v[i]; }
        }
    }
    // 2: counts how light and dark are spread in both frames (32 steps each, soft, finer in the dark), only in the part of the
    // scene that both show: a fast turn brings in so much that is new that it looked like a cut. Plain walls fooled the old check.
    kernel void spreadOfLight(texture2d<float, access::sample> a [[texture(0)]],
                              texture2d<float, access::sample> b [[texture(1)]],
                              device atomic_uint* counts [[buffer(0)]],
                              constant float2& camera [[buffer(1)]],
                              constant float& scale [[buffer(2)]],
                              uint2 gid [[thread_position_in_grid]]) {
        float2 size = float2(a.get_width(), a.get_height()), p = float2(gid) + 0.5, h = 0.5 * camera / scale;
        if (any(p - h < 0.5) || any(p + h < 0.5) || any(p - h > size - 0.5) || any(p + h > size - 0.5)) return;
        for (uint f = 0; f < 2; f++) {
            float v = sqrt(saturate(f == 0 ? a.sample(lin, p - h).r : b.sample(lin, p + h).r)) * 31.0;
            uint k = min(uint(v), 30u), part = uint((v - float(k)) * 256.0);
            atomic_fetch_add_explicit(counts + 2 + f * 32 + k, 256 - part, memory_order_relaxed);
            atomic_fetch_add_explicit(counts + 2 + f * 32 + k + 1, part, memory_order_relaxed);
        }
    }
    kernel void judgeCut(device uint* counts [[buffer(0)]], constant float& limit [[buffer(1)]], uint gid [[thread_position_in_grid]]) {
        if (gid > 0) return;
        float total = 0.0, changed = 0.0;
        for (uint k = 0; k < 32; k++) {
            float x = float(counts[2 + k]), y = float(counts[34 + k]);
            total += x; changed += fabs(x - y);
        }
        changed *= 0.5 / max(total, 1.0);
        counts[0] = changed > limit ? 1 : 0;
        counts[1] = uint(changed * 10000.0);
    }

    // 3×3 vector median: the neighbour whose summed distance to the others is smallest.
    kernel void vectorMedian(texture2d<float, access::read> src [[texture(0)]],
                             texture2d<float, access::write> dst [[texture(1)]],
                             uint2 gid [[thread_position_in_grid]]) {
        int w = src.get_width(), h = src.get_height();
        if (int(gid.x) >= w || int(gid.y) >= h) return;
        float2 v[9];
        int k = 0;
        for (int dy = -1; dy <= 1; dy++)
            for (int dx = -1; dx <= 1; dx++)
                v[k++] = src.read(uint2(clamp(int2(gid) + int2(dx, dy), int2(0), int2(w - 1, h - 1)))).xy;
        float best = 1e9; float2 bv = v[4];
        for (int i = 0; i < 9; i++) {
            float s = 0;
            for (int j = 0; j < 9; j++) s += distance(v[i], v[j]);
            if (s < best) { best = s; bv = v[i]; }
        }
        dst.write(float4(bv, 0, 0), gid);
    }

    // (Capture120) One vector per 8×8 px at full resolution. Tries the half-res field around this block,
    // the wide field (64 px blocks: the camera's own motion) and "not moving", then walks to the best
    // quarter pixel. Compares a 16×16 px area, so single blades of grass can't mislead it.
    // A match between two empty patches (sky before and after a pole) proves nothing: it costs a little extra.
    static float emptyCost(float sum, float squares, float n, float weight) { float m = sum / n; return weight * max(0.0, FLATBELOW - sqrt(max(0.0, squares / n - m * m))); }
    static float areaCost(texture2d<float, access::sample> a, texture2d<float, access::sample> b, float2 c, float2 v, float weight = EMPTY) {
        float s = 0, s1 = 0, s2 = 0, n = 0.01;
        float2 h = 0.5 * v, size = float2(a.get_width(), a.get_height());
        bool safe = all(c - 11.0 - fabs(h) >= 0) && all(c + 11.0 + fabs(h) <= size);
        for (int y = 0; y < 8; y++)
            for (int x = 0; x < 4; x++) {
                float2 p = c + float2(x * 2 + (y & 1), y) * 2.0 - 7.0;
                if (safe || (inside(p - h, size) && inside(p + h, size))) {
                    float ya = a.sample(lin, p - h).r, yb = b.sample(lin, p + h).r;
                    s += fabs(ya - yb); s1 += ya; s2 += ya * ya; n += 1.0;
                } else s += neutral;
            }
        return s * (1.0 / 32.0) + emptyCost(s1, s2, n, weight);
    }
    // How much there is to see in that area, in either frame (the weaker of the two).
    static float areaContrast(texture2d<float, access::sample> a, texture2d<float, access::sample> b, float2 c, float2 v) {
        float a1 = 0, a2 = 0, b1 = 0, b2 = 0;
        for (int y = 0; y < 4; y++)
            for (int x = 0; x < 4; x++) {
                float2 p = c + float2(x, y) * 4.0 - 6.0;
                float ya = a.sample(lin, p - 0.5 * v).r, yb = b.sample(lin, p + 0.5 * v).r;
                a1 += ya; a2 += ya * ya; b1 += yb; b2 += yb * yb;
            }
        return sqrt(max(0.0, min(a2 / 16.0 - a1 * a1 / 256.0, b2 / 16.0 - b1 * b1 / 256.0)));
    }
    // Two movements can both seem right for a block: a helmet that stands still, and the sky passing behind it. Look at what
    // each one shows, where it was before and after: if the other movement explains that just as well, it is no proof.
    static bool rivalWins(texture2d<float, access::sample> a, texture2d<float, access::sample> b, float2 c, float2 v, float2 rival) {
        float2 d = 0.5 * (rival - v);
        float mine = min(areaCost(a, b, c + d, rival, 0.0), areaCost(a, b, c - d, rival, 0.0));
        float its = min(areaCost(a, b, c - d, v, 0.0), areaCost(a, b, c + d, v, 0.0));
        return its - BTRUST * areaCost(a, b, c, rival, 0.0) > mine - BTRUST * areaCost(a, b, c, v, 0.0) + 0.004;
    }
    // The wide field a bit further in from the edge, where both frames still show the same things.
    static float2 innerCamera(texture2d<float, access::read> wide, float2 part) {
        float2 n = float2(wide.get_width(), wide.get_height());
        return wide.read(uint2(min(clamp(part, 0.2, 0.8) * n, n - 1.0))).xy;
    }
    kernel void refineField(texture2d<float, access::sample> a [[texture(0)]],
                            texture2d<float, access::sample> b [[texture(1)]],
                            texture2d<float, access::read> half_ [[texture(2)]],
                            texture2d<float, access::read> wide [[texture(3)]],
                            texture2d<float, access::write> dst [[texture(4)]],
                            uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        float2 c = float2(gid) * 8.0 + 4.0;
        int2 hb = int2(gid / 2), hm = int2(half_.get_width(), half_.get_height()) - 1;
        int2 side = int2((gid.x & 1) ? 1 : -1, (gid.y & 1) ? 1 : -1);
        float2 near = half_.read(uint2(clamp(hb, int2(0), hm))).xy;
        uint2 wb = min(uint2(c / (float2(a.get_width(), a.get_height()) / float2(wide.get_width(), wide.get_height()))),
                       uint2(wide.get_width() - 1, wide.get_height() - 1));
        float2 cands[8] = { near,
            half_.read(uint2(clamp(hb + int2(side.x, 0), int2(0), hm))).xy,
            half_.read(uint2(clamp(hb + int2(0, side.y), int2(0), hm))).xy,
            half_.read(uint2(clamp(hb + side, int2(0), hm))).xy,
            half_.read(uint2(clamp(hb - side, int2(0), hm))).xy,
            wide.read(wb).xy, float2(0), innerCamera(wide, c / float2(a.get_width(), a.get_height())) };
        float best = 1e9, costs[8]; float2 v = near;
        for (int i = 0; i < 8; i++) {
            bool tried = false;
            for (int k = 0; k < i; k++) tried = tried || all(fabs(cands[k] - cands[i]) < 0.5);
            if (tried) { costs[i] = 1e9; continue; }
            float cost = areaCost(a, b, c, cands[i]) - (i == 0 ? 0.0015 : 0.0)  + 0.00015 * min(distance(cands[i], cands[5]), 40.0);
            costs[i] = cost;
            if (cost < best) { best = cost; v = cands[i]; }
        }
        float2 rival = v; float second = best + BMARGIN;
        for (int i = 0; i < 8; i++)
            if (distance(cands[i], v) > 4.0 && costs[i] < second) { second = costs[i]; rival = cands[i]; }
        if (any(rival != v) && rivalWins(a, b, c, v, rival)) { v = rival; best = second; }
        for (float step = 1.0; step >= 0.25; step *= 0.5) {
            float2 mid = v;
            for (int dy = -1; dy <= 1; dy++)
                for (int dx = -1; dx <= 1; dx++) {
                    if (dx == 0 && dy == 0) continue;
                    float2 t = mid + float2(dx, dy) * step;
                    float cost = areaCost(a, b, c, t);
                    if (cost < best) { best = cost; v = t; }
                }
        }
        dst.write(float4(v, 0, 0), gid);
    }


    // Tries the neighbours' movement on every block; agreeing with most of them counts a little, so lone chance matches lose.
    kernel void spreadField(texture2d<float, access::read> src [[texture(0)]],
                            texture2d<float, access::write> dst [[texture(1)]],
                            texture2d<float, access::sample> a [[texture(2)]],
                            texture2d<float, access::sample> b [[texture(3)]],
                            constant int& stride [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
        int2 n = int2(src.get_width(), src.get_height());
        if (any(int2(gid) >= n)) return;
        float2 v[9];
        for (int i = 0; i < 9; i++) v[i] = src.read(uint2(clamp(int2(gid) + int2(i % 3 - 1, i / 3 - 1) * stride, int2(0), n - 1))).xy;
        float2 c = float2(gid) * 8.0 + 4.0;
        float best = 1e9; float2 pick = v[4];
        float spread = 0.0;
        for (int i = 0; i < 9; i++) spread = max(spread, distance(v[i], v[4]));
        if (spread < 1.0) { dst.write(float4(pick, 0, 0), gid); return; }      // all agree: nothing to settle
        for (int j = 0; j < 9; j++) {
            int i = (j + 4) % 9;                            // its own first
            bool tried = false;
            for (int k = 0; k < j; k++) tried = tried || all(fabs(v[(k + 4) % 9] - v[i]) < 0.5);
            if (tried) continue;
            float apart = 0.0;
            for (int k = 0; k < 9; k++) apart += k == 4 ? 0.0 : min(distance(v[k], v[i]), 16.0);
            float cost = areaCost(a, b, c, v[i]) + SMOOTH * apart;
            if (cost < best) { best = cost; pick = v[i]; }
        }
        float apart = 4.0; float2 rival = pick;
        for (int i = 0; i < 9; i++) if (distance(v[i], pick) > apart) { apart = distance(v[i], pick); rival = v[i]; }
        if (any(rival != pick) && rivalWins(a, b, c, pick, rival)) pick = rival;
        dst.write(float4(pick, 0, 0), gid);
    }

    // (Capture120) Counts, per pixel, frames in a row without change (up to 8; the card's noise is ±3 levels).
    kernel void updateStill(texture2d<float, access::read> a [[texture(0)]],
                            texture2d<float, access::read> b [[texture(1)]],
                            texture2d<float, access::read_write> still [[texture(2)]],
                            constant int& startOver [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= still.get_width() || gid.y >= still.get_height()) return;
        float s = startOver ? 0.0 : still.read(gid).r;
        bool same = fabs(a.read(gid).r - b.read(gid).r) <= 5.5 / 255.0;
        still.write(float4(same ? min(s + 0.125, 1.0) : 0.0), gid);
    }

    // (Capture120) Catmull-Rom: reads between pixels without the blur of plain bilinear sampling.
    static float sharpRead(texture2d<float, access::sample> t, float2 p) {
        float2 c = floor(p - 0.5) + 0.5, f = p - c;
        float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f)), w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
        float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f)), w3 = f * f * (-0.5 + 0.5 * f);
        float2 w12 = w1 + w2, m = c + w2 / w12, l = c - 1.0, r = c + 2.0;
        float v = t.sample(lin, float2(m.x, m.y)).r * w12.x * w12.y
            + t.sample(lin, float2(l.x, m.y)).r * w0.x * w12.y + t.sample(lin, float2(r.x, m.y)).r * w3.x * w12.y
            + t.sample(lin, float2(m.x, l.y)).r * w12.x * w0.y + t.sample(lin, float2(m.x, r.y)).r * w12.x * w3.y;
        float w = w12.x * w12.y + (w0.x + w3.x) * w12.y + w12.x * (w0.y + w3.y);
        return saturate(v / w);
    }

    struct ColorAdjust { float strength; float saturation; };

    // Undo the Elgato Game Capture Neo's HDR → SDR tone mapping (console HDR on). The card adapts its
    // tone mapping to the content, so this was fitted on two PS5 captures, each recorded with HDR off
    // and on: the system UI and GTA VI gameplay. A smooth cubic applied to R′, G′ and B′, pinned at
    // f(0) = 0 and f(1) = 1 so highlights keep gradation up to white (an earlier binned lookup table
    // was jagged, which banded gradients, and clipped everything above 94 %). Then saturation ×0.958.
    // Held-out error (0–255): UI 19.8 vs 32.1 uncorrected, game 13.7 vs 26.7.
    static float undoToneMap(float v) {
        float x = saturate(v);
        return x * (1.7382 + x * (-1.0329 + x * 0.2947));
    }

    // Video-range BT.709 Y'CbCr → R'G'B', then (strength > 0) the tone-mapping fix above, with
    // ±½-level dither so the curve's shadow lift doesn't band smooth 8-bit gradients.
    static float4 toRGB(float y, float2 cbcr, constant ColorAdjust& C, uint2 gid) {
        float Y = (y * 255.0 - 16.0) / 219.0;
        float Cb = (cbcr.x * 255.0 - 128.0) / 224.0;
        float Cr = (cbcr.y * 255.0 - 128.0) / 224.0;
        float3 rgb = saturate(float3(Y + 1.5748 * Cr, Y - 0.1873 * Cb - 0.4681 * Cr, Y + 1.8556 * Cb));
        if (C.strength > 0.0) {
            float3 fixedRGB = float3(undoToneMap(rgb.r), undoToneMap(rgb.g), undoToneMap(rgb.b));
            float l = dot(fixedRGB, float3(0.2126, 0.7152, 0.0722));
            fixedRGB = l + (fixedRGB - l) * C.saturation;
            rgb = mix(rgb, fixedRGB, C.strength);
            float noise = fract(52.9829189 * fract(dot(float2(gid), float2(0.06711056, 0.00583715))));  // interleaved gradient noise
            rgb += (noise - 0.5) / 255.0;
        }
        return float4(saturate(rgb), 1.0);
    }

    kernel void convert(texture2d<float, access::sample> y [[texture(0)]],
                        texture2d<float, access::sample> c [[texture(1)]],
                        texture2d<float, access::write> out [[texture(2)]],
                        constant ColorAdjust& C [[buffer(1)]],
                        uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        float2 p = float2(gid) + 0.5;
        out.write(toRGB(y.sample(lin, p).r, c.sample(lin, p * 0.5).rg, C, gid), gid);
    }

    struct SynthParams { float t; float blockSize; int blocksX, blocksY; float errThreshold; };

    // 3×3 patch difference (half-res luma) between A at p − t·v and B at p + (1 − t)·v. Empty patches (sky, which would
    // match itself through a pole or a handlebar) cost extra; four samples further out help to see an edge nearby.
    static float patchCost(texture2d<float, access::sample> a, texture2d<float, access::sample> b, float2 p, float2 v, float t, float weight = EMPTYP) {
        float2 pa = p - t * v, pb = p + (1.0 - t) * v;
        float s = 0, s1 = 0, s2 = 0;
        for (int dy = -1; dy <= 1; dy++)
            for (int dx = -1; dx <= 1; dx++) {
                float2 o = float2(dx, dy);
                float ya = a.sample(lin, pa + o).r, yb = b.sample(lin, pb + o).r;
                s += fabs(ya - yb); s1 += ya; s2 += ya * ya;
            }
        return s + weight * 9.0 * max(0.0, FLATP - sqrt(max(0.0, s2 / 9.0 - s1 * s1 / 81.0)));
    }

    // (Capture120) 1 when the thing at `p` (full-res px) moves like `v`, 0 when it is something else (a car in front) or outside.
    static float belongs(texture2d<float, access::read> mv, float2 p, float2 v, float2 size, float block) {
        if (!inside(p, size)) return 0.0;
        float2 f = mv.read(min(uint2(p / block), uint2(mv.get_width() - 1, mv.get_height() - 1))).xy;
        float allowed = 3.0 + 0.15 * length(v);
        return 1.0 - smoothstep(allowed, 2.0 * allowed, distance(f, v));
    }

    // (Capture120) Beside something in front (your car), the background shows in only one of the two frames. Blocks there
    // have no true match and grab any similar patch, often a dark one. Such a block gets the background's motion when
    // that explains it: one end on the background, the other hidden behind something that moves differently.
    kernel void cleanField(texture2d<float, access::read> mv [[texture(0)]],
                           texture2d<float, access::read> wide [[texture(1)]],
                           texture2d<float, access::write> dst [[texture(2)]],
                           texture2d<float, access::sample> a [[texture(3)]],
                           texture2d<float, access::sample> b [[texture(4)]],
                           uint2 gid [[thread_position_in_grid]]) {
        int2 n = int2(mv.get_width(), mv.get_height());
        if (any(int2(gid) >= n)) return;
        float2 v = mv.read(gid).xy, c = float2(gid) * 8.0 + 4.0, size = float2(a.get_width(), a.get_height());
        int2 wn = int2(wide.get_width(), wide.get_height()), wb = int2(c / size * float2(wn));
        bool loose = max(belongs(mv, c - 0.5 * v, v, size, 8.0), belongs(mv, c + 0.5 * v, v, size, 8.0)) < 0.5;
        if (loose || areaCost(a, b, c, v, 0.0) > 0.045 + 0.7 * areaContrast(a, b, c, v)) {
            float allowed = 3.0 + 0.15 * length(v), support = 0.0;
            for (int dy = -2; dy <= 2; dy++)
                for (int dx = -2; dx <= 2; dx++)
                    support += distance(mv.read(uint2(clamp(int2(gid) + int2(dx, dy), int2(0), n - 1))).xy, v) < allowed ? 1.0 : 0.0;
            float2 around[10];
            for (int i = 0; i < 9; i++) around[i] = wide.read(uint2(clamp(wb + int2(i % 3 - 1, i / 3 - 1) * 3, int2(0), wn - 1))).xy;
            around[9] = innerCamera(wide, c / size);
            float best = 0.5; float2 pick = v;
            for (int i = 0; i < 10; i++) {
                float2 w = around[i];
                if (length(w) < 6.0) continue;
                int same = 0;                          // the background fills much of the surroundings; a passing object doesn't
                for (int j = 0; j < 9; j++) same += distance(around[j], w) < 4.0 + 0.2 * length(w) ? 1 : 0;
                if (same < 2) continue;
                float sa = belongs(mv, c - 0.5 * w, w, size, 8.0), sb = belongs(mv, c + 0.5 * w, w, size, 8.0);
                bool hidden = max(sa, sb) > 0.5 && min(sa, sb) < 0.5;
                if (!hidden && !(loose && support < 15.0)) continue;
                if (max(sa, sb) <= best) continue;
                if (min(areaCost(a, b, c + 0.5 * w, w, 0.0), areaCost(a, b, c - 0.5 * w, w, 0.0)) > 0.03 + 0.2 * areaContrast(a, b, c, float2(0))) continue;   // no: something stands in front here
                best = max(sa, sb); pick = w;
            }
            v = pick;
        }
        dst.write(float4(v, 0, 0), gid);
    }

    // Per pixel (at half resolution), pick the vector that best explains it: the smooth field,
    // one of the 4 nearest blocks, or "not moving" (static HUD over a moving scene).
    kernel void selectVectors(texture2d<float, access::sample> a [[texture(0)]],
                              texture2d<float, access::sample> b [[texture(1)]],
                              texture2d<float, access::read> mv [[texture(2)]],
                              texture2d<float, access::write> dst [[texture(3)]],
                              texture2d<float, access::read> wide [[texture(4)]],
                              constant SynthParams& P [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        float2 p = float2(gid) + 0.5;                 // half-res pixel
        float2 bcoord = p * 2.0 / P.blockSize - 0.5;  // block grid (block size is in full-res px)
        int2 b0 = int2(floor(bcoord));
        float2 f = bcoord - float2(b0);
        int2 maxB = int2(P.blocksX - 1, P.blocksY - 1);
        float2 v00 = mv.read(uint2(clamp(b0, int2(0), maxB))).xy;
        float2 v10 = mv.read(uint2(clamp(b0 + int2(1, 0), int2(0), maxB))).xy;
        float2 v01 = mv.read(uint2(clamp(b0 + int2(0, 1), int2(0), maxB))).xy;
        float2 v11 = mv.read(uint2(clamp(b0 + int2(1, 1), int2(0), maxB))).xy;
        float2 vs = mix(mix(v00, v10, f.x), mix(v01, v11, f.x), f.y);

        float2 camera = wide.read(min(uint2(p / float2(dst.get_width(), dst.get_height()) * float2(wide.get_width(), wide.get_height())),
                                      uint2(wide.get_width() - 1, wide.get_height() - 1))).xy;
        float2 full = float2(a.get_width(), a.get_height()) * 2.0;
        float2 cands[8] = { vs, v00, v10, v01, v11, float2(0), camera, innerCamera(wide, p * 2.0 / full) };
        float bias[8] = { 0.0, 0.06, 0.06, 0.06, 0.06, 0.06, 0.25, 0.28 };
        float2 q = p * 2.0;
        bool hidden = false;
        if (length(v00) > 6.0) {
            float sa = belongs(mv, q - P.t * v00, v00, full, P.blockSize), sb = belongs(mv, q + (1.0 - P.t) * v00, v00, full, P.blockSize);
            hidden = max(sa, sb) > 0.5 && min(sa, sb) < 0.5;
        }
        float best = 1e9, costs[8] = { 1e9, 1e9, 1e9, 1e9, 1e9, 1e9, 1e9, 1e9 }; float2 v = vs;
        bool agree = !hidden && max(max(distance(v00, vs), distance(v10, vs)), max(distance(v01, vs), distance(v11, vs))) < 1.0;
        if (agree && patchCost(a, b, p, vs * 0.5, P.t, 0.0) < 0.12) {       // the blocks agree and the two frames match: done
            dst.write(float4(vs, 0, 0), gid);
            return;
        }
        for (int i = 0; i < 8; i++) {
            if (i > 0 && i < 5 && distance(cands[i], vs) < 0.5) continue;
            float cost = patchCost(a, b, p, cands[i] * 0.5, P.t) + bias[i];
            // Only one frame can see this spot: the two can't match, so judge by whether a side clearly belongs.
            if (cost > 0.45 || hidden) {
                float2 w = cands[i];
                float sa = belongs(mv, q - P.t * w, w, full, P.blockSize), sb = belongs(mv, q + (1.0 - P.t) * w, w, full, P.blockSize);
                if (max(sa, sb) > 0.5 && min(sa, sb) < 0.5) cost = min(cost, 0.45 + bias[i]);
                else if (hidden && max(sa, sb) < 0.5 && (any(w != 0) || cost > 0.2)) cost += 0.45;   // a real standstill match (map, text) stays
            }
            costs[i] = cost;
            if (cost < best) { best = cost; v = cands[i]; }
        }
        // Two movements can both seem right: a helmet that stands still, and the sky passing behind it. Look at what each one
        // shows, where it was before and after: if the other movement explains that just as well, it is no proof.
        if (!agree) {
            float2 rival = v; float second = best + MARGIN;
            for (int i = 0; i < 8; i++)
                if (distance(cands[i], v) > 4.0 && costs[i] < second) { second = costs[i]; rival = cands[i]; }
            if (any(rival != v)) {
                float mine = min(patchCost(a, b, p + (rival - v) * 0.5 * P.t, rival * 0.5, P.t), patchCost(a, b, p - (rival - v) * 0.5 * (1.0 - P.t), rival * 0.5, P.t));
                float its = min(patchCost(a, b, p + (v - rival) * 0.5 * P.t, v * 0.5, P.t), patchCost(a, b, p - (v - rival) * 0.5 * (1.0 - P.t), v * 0.5, P.t));
                if (its - second * TRUST > mine - best * TRUST) v = rival;
            }
        }
        dst.write(float4(v, 0, 0), gid);
    }

    kernel void synthesize(texture2d<float, access::sample> ay [[texture(0)]],
                           texture2d<float, access::sample> ac [[texture(1)]],
                           texture2d<float, access::sample> by [[texture(2)]],
                           texture2d<float, access::sample> bc [[texture(3)]],
                           texture2d<float, access::read> sel [[texture(4)]],
                           texture2d<float, access::write> out [[texture(5)]],
                           texture2d<float, access::read> still [[texture(6)]],
                           texture2d<float, access::read> mv [[texture(7)]],
                           constant SynthParams& P [[buffer(0)]],
                           constant ColorAdjust& C [[buffer(1)]],
                           constant uint* cut [[buffer(2)]],
                           uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        float2 p = float2(gid) + 0.5;
        float t = P.t;
        if (cut[0] != 0) {          // scene cut: show the nearer real frame, untouched
            bool first = t < 0.5;
            out.write(toRGB(first ? ay.sample(lin, p).r : by.sample(lin, p).r,
                            first ? ac.sample(lin, p * 0.5).rg : bc.sample(lin, p * 0.5).rg, C, gid), gid);
            return;
        }
        float2 v = sel.read(min(gid / 2, uint2(sel.get_width() - 1, sel.get_height() - 1))).xy;

        float2 pa = p - t * v, pb = p + (1.0 - t) * v;
        float ya = sharpRead(ay, pa), yb = sharpRead(by, pb);
        float2 ca = ac.sample(lin, pa * 0.5).rg, cb = bc.sample(lin, pb * 0.5).rg;

        // Where the two sides disagree (occlusion), lean on the frame nearer in time.
        float wa = 1.0 - t;
        float2 full = float2(out.get_width(), out.get_height());
        float k = smoothstep(P.errThreshold, 2.0 * P.errThreshold, fabs(ya - yb));
        bool ia = inside(pa, full), ib = inside(pb, full);
        if (!ia || !ib) k = 1.0;
        float lost = 0.0;
        if (k > 0.0) {
            // Take the frame that can really see this spot: not the car in front of it, not beyond the edge.
            float sa = belongs(mv, pa, v, full, P.blockSize), sb = belongs(mv, pb, v, full, P.blockSize);
            if (length(v) > 3.0) {                    // and not a piece of the map or text, which stays where it is
                uint2 last = uint2(out.get_width(), out.get_height()) - 1;
                if (ia && still.read(min(uint2(pa), last)).r > 0.95) sa = 0.0;
                if (ib && still.read(min(uint2(pb), last)).r > 0.95) sb = 0.0;
            }
            float later = t < 0.5 ? 1.0 : 0.0;      // can't tell: the frame nearer in time, sharp, as before
            float only = fabs(sa - sb) > 0.25 ? (sa > sb ? 1.0 : 0.0) : (ia == ib ? later : (ia ? 1.0 : 0.0));
            wa = mix(wa, only, k);
            lost = k * (1.0 - saturate(2.0 * max(sa, sb)));
        }
        float y = mix(yb, ya, wa);
        float2 cc = mix(cb, ca, wa);

        // Where the movement nearby disagrees, pixels choosing on their own make a ragged, blocky edge. Mix what the
        // neighbours' movements would show here, the ones whose two frames agree counting most: a soft edge, as if blurred by speed.
        {
            int2 sl = int2(sel.get_width(), sel.get_height()) - 1, sg = int2(gid / 2);
            float2 nv[8]; float uneven = 0.0;
            for (int i = 0; i < 8; i++) {
                int2 o = int2(i < 3 ? i - 1 : (i == 3 ? -1 : (i == 4 ? 1 : i - 6)), i < 3 ? -1 : (i < 5 ? 0 : 1)) * REACH;
                nv[i] = sel.read(uint2(clamp(sg + o, int2(0), sl))).xy;
                uneven = max(uneven, distance(nv[i], v));
            }
            float soft = smoothstep(1.0, 4.0, uneven);
            if (soft > 0.0) {
                float w0 = exp(-(ia && ib ? fabs(ya - yb) : 0.15) * AGREE) + 0.02, sum = w0, ys = y * w0; float2 cs = cc * w0;
                for (int i = 0; i < 8; i++) {
                    float2 a2 = p - t * nv[i], b2 = p + (1.0 - t) * nv[i];
                    bool i1 = inside(a2, full), i2 = inside(b2, full);
                    if (!i1 && !i2) continue;
                    float y1 = ay.sample(lin, a2).r, y2 = by.sample(lin, b2).r, s1 = belongs(mv, a2, nv[i], full, P.blockSize), s2 = belongs(mv, b2, nv[i], full, P.blockSize);
                    float m = i1 && i2 ? (s1 * (1.0 - t) + 0.05) / (s1 * (1.0 - t) + s2 * t + 0.1) : (i1 ? 1.0 : 0.0);
                    float w = exp(-(i1 && i2 ? fabs(y1 - y2) : 0.15) * AGREE) * (0.1 + max(s1, s2)) * (i % 2 == 0 && i != 4 ? 0.7 : 1.0) + 0.004;
                    ys += w * mix(y2, y1, m); sum += w;
                    cs += w * mix(bc.sample(lin, b2 * 0.5).rg, ac.sample(lin, a2 * 0.5).rg, m);
                }
                y = mix(y, ys / sum, soft); cc = mix(cc, cs / sum, soft);
            }
        }
        if (lost > 0.0) {                             // no frame fits: a soft mix of the real ones, never a hard patch
            y = mix(y, mix(by.sample(lin, p).r, ay.sample(lin, p).r, 1.0 - t), lost);
            cc = mix(cc, mix(bc.sample(lin, p * 0.5).rg, ac.sample(lin, p * 0.5).rg, 1.0 - t), lost);
        }

        // On-screen display: near pixels that stood still for 8 frames (a quarter second), keep what is really there, unless
        // the moving picture says nearly the same anyway (sky, dark walls).
        int2 size = int2(out.get_width(), out.get_height()) - 1;
        float count = 0;
        for (int dy = -1; dy <= 1; dy++)
            for (int dx = -1; dx <= 1; dx++)
                count += still.read(uint2(clamp(int2(gid) + int2(dx, dy), int2(0), size))).r > 0.95 ? 1.0 : 0.0;
        if (count > 0) {
            float ys = 0.5 * (ay.sample(lin, p).r + by.sample(lin, p).r);
            float2 cs = 0.5 * (ac.sample(lin, p * 0.5).rg + bc.sample(lin, p * 0.5).rg);
            float keep = smoothstep(1.0, 4.0, count) * smoothstep(3.0 / 255.0, 9.0 / 255.0, max(fabs(ys - y), length(cs - cc)));
            y = mix(y, ys, keep);
            cc = mix(cc, cs, keep);
        }
        out.write(toRGB(y, cc, C, gid), gid);
    }
    """
}
