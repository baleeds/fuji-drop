import Foundation
import simd

/// Averages a burst (frames of one scene at the same exposure) into one cleaner frame: with N
/// frames, noise falls by about √N where nothing moved (docs/NOISE-PLAN.md).
///
/// Built on the HDR merge's parts (`HDRMerger`): the same LibRaw frames, Vision homography
/// alignment and bilinear warping while merging, the 8× smaller block grid and the coverage
/// crop. What differs:
/// 1. **Every frame counts equally** wherever it agrees with the reference. (The HDR merge takes
///    midtones from the reference alone, which is why it can live with small alignment errors.)
/// 2. **Agreement is measured against the noise, not a fixed ½ stop.** For each frame and
///    channel, the block differences to the reference are scaled by √(reference level) (shot
///    noise grows with the square root of the signal) and their spread measured robustly (MAD).
///    A block counts fully below `ghostStart` × that spread and not at all beyond `ghostEnd` ×.
///    No camera noise model is needed: the burst measures its own.
/// 3. **A per-pixel check** on luminance, on 3×3 averages, calibrated the same way. It catches
///    what blocks are too coarse for (a twig in the wind) and keeps detail sharp where the
///    alignment is off by a pixel, at the cost of less smoothing there.
/// 4. Where the reference and a frame disagree about clipping, the frame drops out there.
///
/// The output is the reference frame with averaged pixels: white-balanced 16-bit, 65535 = the
/// sensor's saturation, ready for `ColorCleanup` and a 16-bit linear DNG like a single save.
public enum BurstStacker {
    public struct Options: Sendable {
        /// Block test: full weight below this many robust standard deviations, none beyond `ghostEnd`.
        public var ghostStart: Float = 3
        public var ghostEnd: Float = 5
        /// Per-pixel test (3×3 luminance averages), same scale.
        public var pixelStart: Float = 3
        public var pixelEnd: Float = 5
        /// Frames measured this far (stops) from the reference's brightness are left out: auto
        /// ISO jumped mid-burst, or the light changed.
        public var maxStops: Float = 0.5
        /// Alignment shifts below this (full-resolution pixels) are ignored (tripod).
        public var minShift: Float = 0.5
        public var align = true
        public init() {}
    }

    public enum StackError: LocalizedError {
        case notEnoughFrames
        case sizeMismatch

        public var errorDescription: String? {
            switch self {
            case .notEnoughFrames: return "A burst needs at least two frames"
            case .sizeMismatch: return "The burst's frames have different sizes"
            }
        }
    }

    public struct Stacked: Sendable {
        /// The reference frame with stacked pixels (white-balanced 16-bit, like LibRaw's).
        public var image: XTransImage
        /// The area every used frame covers (pixels): the DNG's default crop.
        public var crop: (x: Int, y: Int, width: Int, height: Int)
        /// Frames that took part (the reference included), and the average number of frames
        /// behind each pixel: √ of it is roughly how much the noise fell.
        public var framesUsed: Int
        public var averageFrames: Float
        /// One line per frame (shift, brightness, noise), for the log.
        public var report: [String]
    }

    /// Rows per strip.
    static let strip = 64
    static let clip: Float = 0.95 * 65535

    public static func stack(_ frames: [XTransImage], reference: Int, options: Options = Options()) throws -> Stacked {
        guard frames.count >= 2, frames.indices.contains(reference) else { throw StackError.notEnoughFrames }
        let w = frames[reference].width, h = frames[reference].height
        guard frames.allSatisfy({ $0.width == w && $0.height == h }) else { throw StackError.sizeMismatch }

        // Brightness relative to the reference: EXIF first, then measured after alignment.
        var gain = frames.map { f -> Float in
            guard let e = f.exposure, let r = frames[reference].exposure else { return 1 }
            return Float(pow(2, e.stops(relativeTo: r)))
        }
        let grids = frames.map { HDRMerger.LowRes($0) }
        var warps = [simd_float3x3?](repeating: nil, count: frames.count)
        var report: [String] = []
        if options.align {
            (warps, report) = HDRMerger.align(frames, reference: reference, gain: gain,
                                              typical: grids[reference].typical, minShift: options.minShift)
        }
        let warped = frames.indices.map { grids[$0].warped(by: warps[$0], into: grids[reference]) }
        var use = frames.indices.map { _ in true }
        for k in frames.indices where k != reference {
            if let measured = HDRMerger.measuredGain(warped[k], against: grids[reference]) { gain[k] = measured }
            if abs(log2(gain[k])) > options.maxStops {
                use[k] = false
                report.append(String(format: "frame %d: %+.2f stops from the reference, left out", k, log2(gain[k])))
            }
        }

        // Block weights per frame, from that frame's own measured noise.
        var blocks = [HDRMerger.GridWeights?](repeating: nil, count: frames.count)
        for k in frames.indices where k != reference && use[k] {
            let (weights, sigma) = blockWeights(warped[k], gain: gain[k], reference: grids[reference], options: options)
            blocks[k] = weights
            let kept = weights.weights.reduce(0, +) / Float(max(weights.weights.count, 1))
            report.append(String(format: "frame %d: %+.2f stops, block noise %.4f/%.4f/%.4f, %.0f %% kept", k,
                                 log2(gain[k]), sigma.x, sigma.y, sigma.z, kept * 100))
        }
        let pixelSigma = frames.indices.map { k -> Float in
            guard k != reference, use[k], let b = blocks[k] else { return 0 }
            return pixelNoise(frames[k], warp: warps[k], gain: gain[k], reference: frames[reference], blocks: b)
        }

        let crop = HDRMerger.coverage(frames.indices.map { use[$0] ? warps[$0] : nil }, width: w, height: h)

        var out = [UInt16](repeating: 0, count: w * h * 3)
        let strips = (h + strip - 1) / strip
        var totals = [Float](repeating: 0, count: strips)
        out.withUnsafeMutableBufferPointer { dst in
            totals.withUnsafeMutableBufferPointer { totals in
                let dst = SendableBox(dst), totals = SendableBox(totals)
                DispatchQueue.concurrentPerform(iterations: strips) { s in
                    totals.value[s] = stackStrip(rows: s * strip..<min(h, (s + 1) * strip), frames: frames, use: use,
                                                 warps: warps, gain: gain, blocks: blocks, pixelSigma: pixelSigma,
                                                 reference: reference, options: options, out: dst.value)
                }
            }
        }
        var image = frames[reference]
        image.pixels = out
        let average = totals.reduce(0, +) / Float(w * h)
        report.append(String(format: "%d frames, %.2f on average per pixel (noise ÷ %.2f)",
                             use.filter { $0 }.count, average, average.squareRoot()))
        return Stacked(image: image, crop: crop, framesUsed: use.filter { $0 }.count, averageFrames: average, report: report)
    }

    // MARK: Agreement with the reference

    /// A ramp from 1 (|z| ≤ start) to 0 (|z| ≥ end).
    @inline(__always)
    static func ramp(_ z: Float, start: Float, end: Float) -> Float {
        min(max((end - abs(z)) / (end - start), 0), 1)
    }

    /// Robust standard deviation: 1.4826 × the median absolute value (the values are
    /// differences, centred on zero). Zero for an empty list.
    static func robustSigma(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        let a = values.map { abs($0) }.sorted()
        return 1.4826 * a[a.count / 2]
    }

    /// Level below which shot noise is no longer the main term (read noise, 0…1 of clip).
    static let noiseFloor: Float = 0.002
    /// The smallest spread a test uses, so noiseless (synthetic) frames still pass when equal.
    static let minSigma: Float = 1e-4

    /// Per block, how much `frame` (warped into the reference grid) agrees with the reference,
    /// per channel, in units of the noise measured over the whole frame. Grown by one block
    /// (minimum over 3×3), so the edges of moving things go too.
    static func blockWeights(_ frame: HDRMerger.LowRes, gain: Float, reference r: HDRMerger.LowRes,
                             options: Options) -> (HDRMerger.GridWeights, SIMD3<Float>) {
        let n = r.lum.count
        var z = [SIMD3<Float>](repeating: .zero, count: n)
        var samples: [[Float]] = [[], [], []]
        for i in 0..<n where frame.valid[i] && !frame.clipped[i] && !r.clipped[i] {
            var d = SIMD3<Float>.zero
            for c in 0..<3 {
                let a = r.rgb[i * 3 + c], v = frame.rgb[i * 3 + c] / gain
                d[c] = (v - a) / max(a, noiseFloor).squareRoot()
            }
            z[i] = d
            if i % 3 == 0 { for c in 0..<3 { samples[c].append(d[c]) } }
        }
        let sigma = simd_max(SIMD3(robustSigma(samples[0]), robustSigma(samples[1]), robustSigma(samples[2])),
                             SIMD3(repeating: minSigma))
        var keep = [Float](repeating: 1, count: n)
        for i in 0..<n {
            if !frame.valid[i] {
                keep[i] = 0
            } else if frame.clipped[i] != r.clipped[i] {
                keep[i] = 0 // one clipped, the other not: they can't be averaged
            } else if !r.clipped[i] {
                let s = z[i] / sigma
                keep[i] = min(ramp(s.x, start: options.ghostStart, end: options.ghostEnd),
                              ramp(s.y, start: options.ghostStart, end: options.ghostEnd),
                              ramp(s.z, start: options.ghostStart, end: options.ghostEnd))
            }
        }
        var grown = keep
        for by in 0..<r.gh {
            for bx in 0..<r.gw {
                var m: Float = 1
                for dy in -1...1 {
                    for dx in -1...1 {
                        let y = by + dy, x = bx + dx
                        if x >= 0, y >= 0, x < r.gw, y < r.gh { m = min(m, keep[y * r.gw + x]) }
                    }
                }
                grown[by * r.gw + bx] = m
            }
        }
        return (HDRMerger.GridWeights(gw: r.gw, gh: r.gh, weights: grown), sigma)
    }

    /// Luminance (white-balanced, 0…65535 scale) of an interleaved pixel.
    @inline(__always)
    static func lum(_ v: SIMD3<Float>) -> Float { (v.x + 2 * v.y + v.z) / 4 }

    /// The spread of the per-pixel test statistic for `frame`: 3×3 luminance-average
    /// differences to the reference, over √(reference level), sampled on a sparse grid where
    /// the block test found full agreement (so motion doesn't inflate it).
    static func pixelNoise(_ frame: XTransImage, warp: simd_float3x3?, gain: Float, reference: XTransImage,
                           blocks: HDRMerger.GridWeights) -> Float {
        let w = reference.width, h = reference.height
        var samples: [Float] = []
        samples.reserveCapacity((w / 16) * (h / 16))
        frame.pixels.withUnsafeBufferPointer { fp in
            reference.pixels.withUnsafeBufferPointer { rp in
                for y in stride(from: 8, to: h - 8, by: 16) {
                    for x in stride(from: 8, to: w - 8, by: 16) where blocks.value(x: x, y: y) >= 0.999 {
                        var rs: Float = 0, fs: Float = 0, ok = true
                        for dy in -1...1 {
                            for dx in -1...1 {
                                let i = ((y + dy) * w + x + dx) * 3
                                rs += lum(SIMD3(Float(rp[i]), Float(rp[i + 1]), Float(rp[i + 2])))
                                guard let v = sample(fp, w, h, warp, x + dx, y + dy) else { ok = false; continue }
                                fs += lum(v)
                            }
                        }
                        guard ok else { continue }
                        let a = rs / 9 / 65535, v = fs / 9 / 65535 / gain
                        guard a < 0.9 else { continue }
                        samples.append((v - a) / max(a, noiseFloor).squareRoot())
                    }
                }
            }
        }
        return max(robustSigma(samples), minSigma)
    }

    /// A frame's pixel at reference position (x, y), through `warp`; nil outside the frame.
    @inline(__always)
    static func sample(_ px: UnsafeBufferPointer<UInt16>, _ w: Int, _ h: Int, _ warp: simd_float3x3?,
                       _ x: Int, _ y: Int) -> SIMD3<Float>? {
        guard let warp else {
            let i = (y * w + x) * 3
            return SIMD3(Float(px[i]), Float(px[i + 1]), Float(px[i + 2]))
        }
        let p = warp * SIMD3<Float>(Float(x), Float(y), 1)
        let sx = p.x / p.z, sy = p.y / p.z
        guard sx >= 0, sy >= 0, sx <= Float(w - 1), sy <= Float(h - 1) else { return nil }
        let (r, g, b) = HDRMerger.bilinear(px, w, h, sx, sy)
        return SIMD3(r, g, b)
    }

    // MARK: Strips

    /// Stacks `rows` into `out`; returns the sum over its pixels of the frames behind each.
    private static func stackStrip(rows: Range<Int>, frames: [XTransImage], use: [Bool], warps: [simd_float3x3?],
                                   gain: [Float], blocks: [HDRMerger.GridWeights?], pixelSigma: [Float],
                                   reference: Int, options: Options, out: UnsafeMutableBufferPointer<UInt16>) -> Float {
        let w = frames[reference].width, h = frames[reference].height
        // One row of margin for the 3×3 luminance averages.
        let top = max(0, rows.lowerBound - 1), bottom = min(h, rows.upperBound + 1)
        let n = (bottom - top) * w
        // The reference, then each used frame warped and normalized to the reference's brightness.
        var values = [[SIMD3<Float>]](repeating: [], count: frames.count)
        var lums = [[Float]](repeating: [], count: frames.count)
        var inside = [[Bool]](repeating: [], count: frames.count)
        for k in frames.indices where use[k] {
            var v = [SIMD3<Float>](repeating: .zero, count: n)
            var ins = [Bool](repeating: false, count: n)
            let warp = k == reference ? nil : warps[k]
            let g = k == reference ? 1 : gain[k]
            frames[k].pixels.withUnsafeBufferPointer { px in
                for y in top..<bottom {
                    for x in 0..<w {
                        guard let s = sample(px, w, h, warp, x, y) else { continue }
                        let o = (y - top) * w + x
                        v[o] = s / g
                        ins[o] = true
                    }
                }
            }
            values[k] = v
            lums[k] = v.map(lum)
            inside[k] = ins
        }
        let ref = values[reference]
        // 3×3 luminance average around a pixel, over the pixels inside.
        func boxLum(_ l: [Float], _ ins: [Bool], _ x: Int, _ y: Int) -> Float? {
            var s: Float = 0, count: Float = 0
            for yy in max(top, y - 1)...min(bottom - 1, y + 1) {
                for xx in max(0, x - 1)...min(w - 1, x + 1) {
                    let o = (yy - top) * w + xx
                    guard ins[o] else { continue }
                    s += l[o]
                    count += 1
                }
            }
            return count > 0 ? s / count : nil
        }
        let all = [Bool](repeating: true, count: n)
        var frameSum: Float = 0
        for y in rows {
            for x in 0..<w {
                let o = (y - top) * w + x
                let r = ref[o]
                let refClipped = r.max() >= clip
                let refBox = boxLum(lums[reference], all, x, y)! / 65535
                let level = max(refBox, noiseFloor).squareRoot()
                var sum = r, total: Float = 1
                for k in frames.indices where k != reference && use[k] && inside[k][o] {
                    var weight = blocks[k]?.value(x: x, y: y) ?? 1
                    guard weight > 0 else { continue }
                    let v = values[k][o]
                    // Clipping is decided on what the sensor recorded (before normalizing).
                    guard (v.max() * gain[k] >= clip) == refClipped else { continue }
                    if !refClipped, let box = boxLum(lums[k], inside[k], x, y) {
                        let z = (box / 65535 - refBox) / level / pixelSigma[k]
                        weight *= ramp(z, start: options.pixelStart, end: options.pixelEnd)
                    }
                    guard weight > 0 else { continue }
                    sum += weight * v
                    total += weight
                }
                frameSum += total
                let result = (sum / total).rounded(.toNearestOrAwayFromZero)
                    .clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 65535))
                let i = (y * w + x) * 3
                out[i] = UInt16(result.x); out[i + 1] = UInt16(result.y); out[i + 2] = UInt16(result.z)
            }
        }
        return frameSum
    }
}
