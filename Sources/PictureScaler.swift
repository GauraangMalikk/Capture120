// Added for Capture120 (2026-12-16); not part of the original MacFrameGen.
//
// Turns a 1080p frame into the picture on screen:
//   1. edge smoothing on the 1080p frame (FXAA method),
//   2. sharpening on the 1080p frame (brings back detail the game's own smoothing softened),
//   3. edge-aware scaling to the screen's real pixels (AMD FSR 1 "EASU"),
//   4. a last light sharpening at full size (AMD FSR 1 "RCAS", with its noise guard).
// Steps 3 and 4 follow AMD FidelityFX Super Resolution 1.0:
//   Copyright (c) 2021 Advanced Micro Devices, Inc. All rights reserved. MIT License; the full notice is in
//   THIRD_PARTY_NOTICES.md.
import Metal

struct PictureSettings: Equatable {
    var enhanced = true
    var sharpness: Float = 0.5      // 0…1
    var smoothing: Float = 0.2      // 0…1
}

final class PictureScaler {
    private let device: MTLDevice
    private let smoothPSO, sharpPSO, scalePSO, finishPSO: MTLComputePipelineState
    private var smoothed, sharpened, scaled: MTLTexture?

    private struct Finish {
        var originX, originY, sizeX, sizeY: Float   // where the picture sits in the window, in pixels
        var sharpness: Float
        var enhanced: Int32
        var padding: SIMD2<Float> = .zero        // the same 32 bytes as in the shader
    }

    init(device: MTLDevice) throws {
        self.device = device
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        func pso(_ name: String) throws -> MTLComputePipelineState {
            try device.makeComputePipelineState(function: library.makeFunction(name: name)!)
        }
        smoothPSO = try pso("smoothEdges")
        sharpPSO = try pso("sharpenSource")
        scalePSO = try pso("scaleUp")
        finishPSO = try pso("finish")
    }

    /// Adds the whole picture stage to `cb`; `dst` gets the finished picture, black bars included.
    func encode(_ cb: MTLCommandBuffer, from src: MTLTexture, to dst: MTLTexture, settings s: PictureSettings) -> Bool {
        let dw = Float(dst.width), dh = Float(dst.height), sw = Float(src.width), sh = Float(src.height)
        let fit = min(dw / sw, dh / sh)
        let w = max(1, (sw * fit).rounded()), h = max(1, (sh * fit).rounded())
        let x = ((dw - w) / 2).rounded(.down), y = ((dh - h) / 2).rounded(.down)
        guard let enc = cb.makeComputeCommandEncoder() else { return false }

        var picture = src
        if s.enhanced {
            if s.smoothing > 0.001 {
                guard let t = texture(&smoothed, src.width, src.height) else { enc.endEncoding(); return false }
                var k = s.smoothing
                run(enc, smoothPSO, [picture, t], &k, MemoryLayout<Float>.stride)
                picture = t
            }
            if s.sharpness > 0.001 {
                guard let t = texture(&sharpened, src.width, src.height) else { enc.endEncoding(); return false }
                var k = s.sharpness
                run(enc, sharpPSO, [picture, t], &k, MemoryLayout<Float>.stride)
                picture = t
            }
            guard let t = texture(&scaled, Int(w), Int(h)) else { enc.endEncoding(); return false }
            var none: Float = 0
            run(enc, scalePSO, [picture, t], &none, MemoryLayout<Float>.stride)
            picture = t
        }
        var f = Finish(originX: x, originY: y, sizeX: w, sizeY: h, sharpness: s.sharpness,
                       enhanced: s.enhanced ? 1 : 0)
        run(enc, finishPSO, [picture, src, dst], &f, MemoryLayout<Finish>.stride)
        enc.endEncoding()
        return true
    }

    private func run<T>(_ enc: MTLComputeCommandEncoder, _ pso: MTLComputePipelineState, _ textures: [MTLTexture],
                        _ params: inout T, _ length: Int) where T: BitwiseCopyable {
        enc.setComputePipelineState(pso)
        for (i, t) in textures.enumerated() { enc.setTexture(t, index: i) }
        enc.setBytes(&params, length: length, index: 0)
        let out = textures.last!
        enc.dispatchThreads(MTLSize(width: out.width, height: out.height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: pso.threadExecutionWidth, height: 8, depth: 1))
    }

    /// Working textures are made once and again only when the window size changes.
    private func texture(_ slot: inout MTLTexture?, _ w: Int, _ h: Int) -> MTLTexture? {
        if let t = slot, t.width == w, t.height == h { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        slot = device.makeTexture(descriptor: d)
        return slot
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    constexpr sampler linPx(coord::pixel, filter::linear, address::clamp_to_edge);
    static float lum(float3 c) { return dot(c, float3(0.299, 0.587, 0.114)); }

    // 1. Edge smoothing (the FXAA method): find jagged edges by contrast, follow each edge to both
    //    ends, and shift the sample a little toward the side the edge is stepping to.
    kernel void smoothEdges(texture2d<float, access::sample> src [[texture(0)]],
                            texture2d<float, access::write> dst [[texture(1)]],
                            constant float& strength [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
        float2 p = float2(gid) + 0.5;
        float3 rgb = src.sample(linPx, p).rgb;
        #define L(x, y) lum(src.sample(linPx, p + float2(x, y)).rgb)
        float m = lum(rgb), n = L(0, -1), s = L(0, 1), e = L(1, 0), w = L(-1, 0);
        float hi = max(m, max(max(n, s), max(e, w))), lo = min(m, min(min(n, s), min(e, w)));
        float range = hi - lo;
        if (range < max(0.04, hi * 0.15)) { dst.write(float4(rgb, 1), gid); return; }

        float nw = L(-1, -1), ne = L(1, -1), sw = L(-1, 1), se = L(1, 1);
        float edgeH = fabs(nw + sw - 2 * w) + 2 * fabs(n + s - 2 * m) + fabs(ne + se - 2 * e);
        float edgeV = fabs(nw + ne - 2 * n) + 2 * fabs(w + e - 2 * m) + fabs(sw + se - 2 * s);
        bool horizontal = edgeH >= edgeV;
        float l1 = horizontal ? n : w, l2 = horizontal ? s : e;
        float g1 = fabs(l1 - m), g2 = fabs(l2 - m);
        float2 across = horizontal ? float2(0, 1) : float2(1, 0);
        float2 along = horizontal ? float2(1, 0) : float2(0, 1);
        float edgeLum = 0.5 * (m + (g1 >= g2 ? l1 : l2));
        if (g1 >= g2) across = -across;
        float limit = 0.25 * max(g1, g2);

        const float steps[10] = { 1, 1, 1, 1, 1.5, 2, 2, 2, 4, 8 };
        float2 start = p + across * 0.5;
        float da = 0, db = 0, ea = 0, eb = 0;
        bool doneA = false, doneB = false;
        for (int i = 0; i < 10 && !(doneA && doneB); i++) {
            if (!doneA) { da += steps[i]; ea = lum(src.sample(linPx, start - along * da).rgb) - edgeLum; doneA = fabs(ea) >= limit; }
            if (!doneB) { db += steps[i]; eb = lum(src.sample(linPx, start + along * db).rgb) - edgeLum; doneB = fabs(eb) >= limit; }
        }
        bool nearA = da < db;
        bool good = ((nearA ? ea : eb) < 0) != (m - edgeLum < 0);
        float shift = good ? 0.5 - min(da, db) / (da + db) : 0.0;

        float avg = (2 * (n + s + e + w) + nw + ne + sw + se) / 12.0;
        float sub = smoothstep(0.0, 1.0, saturate(fabs(avg - m) / range));
        shift = max(shift, sub * sub * 0.5);
        float3 smoothRGB = src.sample(linPx, p + across * shift).rgb;
        dst.write(float4(mix(rgb, smoothRGB, strength), 1), gid);
    }

    // RCAS: sharpen each pixel as far as its neighbours allow without halos or clipping, and less
    // where the pixel looks like noise.
    static float3 rcas(float3 b, float3 d, float3 e, float3 f, float3 h, float strength) {
        float bl = lum(b), dl = lum(d), el = lum(e), fl = lum(f), hl = lum(h);
        float top = max(el, max(max(bl, dl), max(fl, hl))), bottom = min(el, min(min(bl, dl), min(fl, hl)));
        float noise = saturate(fabs(0.25 * (bl + dl + fl + hl) - el) / max(top - bottom, 1e-4));
        float3 mn = min(min(b, d), min(f, h)), mx = max(max(b, d), max(f, h));
        float3 low = min(mn, e) / max(4.0 * mx, 1e-4);
        float3 high = (1.0 - max(mx, e)) / min(4.0 * mn - 4.0, -1e-4);
        float3 l3 = max(-low, high);
        float lobe = max(-0.1875, min(max(l3.r, max(l3.g, l3.b)), 0.0)) * strength * (1.0 - 0.5 * noise);
        return saturate((lobe * (b + d + f + h) + e) / (4.0 * lobe + 1.0));
    }

    // 2. Sharpening at 1080p.
    kernel void sharpenSource(texture2d<float, access::sample> src [[texture(0)]],
                              texture2d<float, access::write> dst [[texture(1)]],
                              constant float& strength [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
        float2 p = float2(gid) + 0.5;
        #define S(x, y) src.sample(linPx, p + float2(x, y)).rgb
        dst.write(float4(rcas(S(0, -1), S(-1, 0), S(0, 0), S(1, 0), S(0, 1), strength), 1), gid);
    }

    // 3. EASU: 12-tap scaling whose filter turns and stretches along the local edge.
    static void edgeAt(thread float2& dir, thread float& len, float w, float a, float b, float c, float d, float e) {
        float dx = d - b, dy = e - a;
        float lx = saturate(fabs(dx) / max(max(fabs(d - c), fabs(c - b)), 1e-5));
        float ly = saturate(fabs(dy) / max(max(fabs(e - c), fabs(c - a)), 1e-5));
        dir += float2(dx, dy) * w;
        len += (lx * lx + ly * ly) * w;
    }
    static void tap(thread float3& sum, thread float& weight, float2 off, float2 dir, float2 len, float lob, float clp, float3 c) {
        float2 v = float2(dot(off, dir), dot(off, float2(-dir.y, dir.x))) * len;
        float d2 = min(dot(v, v), clp);
        float wB = 0.4 * d2 - 1.0, wA = lob * d2 - 1.0;
        wB = 1.5625 * wB * wB - 0.5625;
        float w = wB * wA * wA;
        sum += c * w; weight += w;
    }
    kernel void scaleUp(texture2d<float, access::read> src [[texture(0)]],
                        texture2d<float, access::write> dst [[texture(1)]],
                        uint2 gid [[thread_position_in_grid]]) {
        int2 top = int2(src.get_width(), src.get_height()) - 1;
        float2 pp = (float2(gid) + 0.5) * float2(top + 1) / float2(dst.get_width(), dst.get_height()) - 0.5;
        float2 base = floor(pp);
        pp -= base;
        int2 q = int2(base);
        #define T(x, y) src.read(uint2(clamp(q + int2(x, y), int2(0), top))).rgb
        float3 b = T(0, -1), c = T(1, -1), e = T(-1, 0), f = T(0, 0), g = T(1, 0), h = T(2, 0);
        float3 i = T(-1, 1), j = T(0, 1), k = T(1, 1), l = T(2, 1), n = T(0, 2), o = T(1, 2);
        float bl = lum(b), cl = lum(c), el = lum(e), fl = lum(f), gl = lum(g), hl = lum(h);
        float il = lum(i), jl = lum(j), kl = lum(k), ll = lum(l), nl = lum(n), ol = lum(o);
        float2 dir = float2(0); float len = 0;
        edgeAt(dir, len, (1 - pp.x) * (1 - pp.y), bl, el, fl, gl, jl);
        edgeAt(dir, len, pp.x * (1 - pp.y), cl, fl, gl, hl, kl);
        edgeAt(dir, len, (1 - pp.x) * pp.y, fl, il, jl, kl, nl);
        edgeAt(dir, len, pp.x * pp.y, gl, jl, kl, ll, ol);
        float d2 = dot(dir, dir);
        dir = d2 < 1.0 / 32768.0 ? float2(1, 0) : dir * rsqrt(d2);
        len = 0.25 * len * len;
        float stretch = 1.0 / max(fabs(dir.x), fabs(dir.y));
        float2 len2 = float2(1.0 + (stretch - 1.0) * len, 1.0 - 0.5 * len);
        float lob = 0.5 - 0.29 * len, clp = 1.0 / lob;
        float3 sum = float3(0); float weight = 0;
        #define TAP(x, y, col) tap(sum, weight, float2(x, y) - pp, dir, len2, lob, clp, col)
        TAP(0, -1, b); TAP(1, -1, c); TAP(-1, 1, i); TAP(0, 1, j); TAP(0, 0, f); TAP(-1, 0, e);
        TAP(1, 1, k); TAP(2, 1, l); TAP(2, 0, h); TAP(1, 0, g); TAP(1, 2, o); TAP(0, 2, n);
        float3 lo = min(min(f, g), min(j, k)), hi = max(max(f, g), max(j, k));
        dst.write(float4(clamp(sum / weight, lo, hi), 1), gid);
    }

    // 4. Last sharpening at full size, and black bars.
    struct Finish { float2 origin; float2 size; float sharpness; int enhanced; float2 padding; };
    kernel void finish(texture2d<float, access::sample> pic [[texture(0)]],
                       texture2d<float, access::sample> plain [[texture(1)]],
                       texture2d<float, access::write> dst [[texture(2)]],
                       constant Finish& F [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
        float2 at = float2(gid) + 0.5 - F.origin;
        if (any(at < 0.0) || any(at > F.size)) { dst.write(float4(0, 0, 0, 1), gid); return; }
        float3 c;
        if (!F.enhanced) {
            c = plain.sample(linPx, at / F.size * float2(plain.get_width(), plain.get_height())).rgb;
        } else {
            #define P(x, y) pic.sample(linPx, at + float2(x, y)).rgb
            c = F.sharpness > 0.001 ? rcas(P(0, -1), P(-1, 0), P(0, 0), P(1, 0), P(0, 1), F.sharpness) : P(0, 0);
        }
        dst.write(float4(c, 1), gid);
    }
    """
}
