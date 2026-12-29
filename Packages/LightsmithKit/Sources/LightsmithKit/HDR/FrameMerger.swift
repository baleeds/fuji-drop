import Foundation
import simd

/// Merges a group of frames of one scene (an exposure bracket, a burst, or a burst of
/// brackets) into one linear image with as much quality as they hold: less noise wherever the
/// frames agree, more range wherever they differ in exposure (docs/STACK-PLAN.md).
///
/// All in white-balanced linear light normalized to the reference frame's exposure, in
/// horizontal strips spread over the cores:
/// 1. **Normalize** each frame by its exposure (EXIF), refined by the measured brightness
///    ratio to the reference. A frame measured more than `maxStops` from what EXIF says is
///    left out (auto ISO jumped unrecorded, or the light changed).
/// 2. **Align** with a Vision homography per frame (`HDRMerger.align`), then per tile
///    (`TileAlignment`: shifts every 16 px, for what moved between frames), warped while merging
///    (Catmull-Rom bicubic, `HDRMerger.bicubic`: bilinear softened every warped frame).
/// 3. **Weight by light gathered**: each frame's normalized value has variance
///    (e·L + R) / e² in reference units, for a frame that gathered e× the reference's light at
///    level L, with read noise R (`noiseFloor`). Weights are the inverse of that, so a frame a
///    stop brighter counts about twice in the midtones and more in the shadows, and a darker one
///    counts little there but carries the highlights.
/// 4. **Unclipped only**: a frame's weight falls from 1 at 80 % of clip to 0 at 95 % (its own
///    recorded maximum channel, dilated 2 px).
/// 5. **Agreement with the anchor** (the reference, or where that's clipped, the darkest
///    frame), measured against the noise rather than a fixed threshold:
///    - per block (8×8) and channel, differences over √level, in units of that frame's
///      robustly measured spread: full weight below `ghostStart`, none beyond `ghostEnd`; grown
///      by one block so the edges of moving things go too;
///    - per pixel, on 3×3 luminance averages, calibrated the same way: catches what blocks are
///      too coarse for (a twig in the wind) and keeps detail sharp where alignment is off by a
///      pixel.
///    Where a frame disagrees (a moving subject), the anchor alone shows there.
/// 6. **Weighted average**, then the false-colour cleanup (`ColorCleanup`), and the brightest
///    value scaled to 1.0 for a half-float DNG.
public enum FrameMerger {
    public struct Options: Sendable {
        /// Block test: full weight below this many robust standard deviations, none beyond `ghostEnd`.
        public var ghostStart: Float = 3
        public var ghostEnd: Float = 5
        /// Per-pixel test (3×3 luminance averages), same scale.
        public var pixelStart: Float = 3
        public var pixelEnd: Float = 5
        /// Saturation weight is 1 below this fraction of clip, 0 at `saturationEnd`.
        public var saturationStart: Float = 0.80
        public var saturationEnd: Float = 0.95
        /// A frame whose measured brightness is this far (stops) from its EXIF exposure is left out.
        public var maxStops: Float = 0.5
        /// Alignment shifts below this (full-resolution pixels) are ignored (tripod).
        public var minShift: Float = 0.5
        public var align = true
        /// Per-tile alignment after the homography (`TileAlignment`).
        public var tileAlign = true
        public var cleanup = true
        public init() {}
    }

    public enum MergeError: LocalizedError {
        case notEnoughFrames
        case sizeMismatch
        /// Every other frame was left out (a changed scene, or exposures EXIF doesn't explain).
        case nothingMatched

        public var errorDescription: String? {
            switch self {
            case .notEnoughFrames: return "A merge needs at least two frames"
            case .sizeMismatch: return "The frames have different sizes"
            case .nothingMatched: return "No other frame matched the reference closely enough to merge"
            }
        }
    }

    /// Rows per strip (each strip holds every frame's warped copy of its rows).
    static let strip = 32
    /// Level (0…1 of clip) where read noise equals shot noise.
    static let noiseFloor: Float = 0.002
    /// The smallest spread a test uses, so noiseless (synthetic) frames still pass when equal.
    static let minSigma: Float = 1e-4

    public static func merge(_ frames: [XTransImage], reference: Int, options: Options = Options()) throws -> MergedImage {
        var frames = frames
        return try merge(&frames, reference: reference, options: options)
    }

    /// Empties `frames` once they're merged, before the colour cleanup, so the decoded frames
    /// (~96 MB each) and the cleanup's copy of the merge aren't in memory together.
    public static func merge(_ frames: inout [XTransImage], reference: Int, options: Options = Options()) throws -> MergedImage {
        guard frames.count >= 2, frames.indices.contains(reference) else { throw MergeError.notEnoughFrames }
        let w = frames[reference].width, h = frames[reference].height
        guard frames.allSatisfy({ $0.width == w && $0.height == h }) else { throw MergeError.sizeMismatch }
        var ref = frames[reference]
        ref.pixels = [] // its metadata, for the DNG

        // 1. Brightness and light gathered relative to the reference, from EXIF when every frame has it.
        let exposures = frames.compactMap(\.exposure)
        let known = exposures.count == frames.count
        var gain = frames.indices.map { k -> Float in
            known ? Float(pow(2, exposures[k].stops(relativeTo: exposures[reference]))) : 1
        }
        let light = frames.indices.map { k -> Float in
            guard known else { return 1 }
            let p = { (e: Exposure) in e.time / (e.fNumber * e.fNumber) }
            return Float(p(exposures[k]) / p(exposures[reference]))
        }

        let grids = frames.map { HDRMerger.LowRes($0) }
        var warps = [simd_float3x3?](repeating: nil, count: frames.count)
        var report: [String] = []
        if options.align {
            (warps, report) = HDRMerger.align(frames, reference: reference, gain: gain,
                                              typical: grids[reference].typical, minShift: options.minShift)
        }
        var warped = frames.indices.map { grids[$0].warped(by: warps[$0].map { FrameWarp(homography: $0, flow: nil) },
                                                           into: grids[reference]) }
        var use = frames.indices.map { _ in true }
        for k in frames.indices where k != reference {
            guard let measured = HDRMerger.measuredGain(warped[k], against: grids[reference]) else { continue }
            if abs(log2(measured / gain[k])) > options.maxStops {
                use[k] = false
                report.append(String(format: "frame %d: %+.2f stops measured, %+.2f expected: left out",
                                     k, log2(measured), log2(gain[k])))
            } else {
                gain[k] = measured
            }
        }
        guard use.filter({ $0 }).count >= 2 else { throw MergeError.nothingMatched }
        let darkest = frames.indices.filter { use[$0] }.min { gain[$0] < gain[$1] }!

        // 2. Per-tile alignment, at the measured brightness; then the grids again through it.
        var frameWarps = warps.map { $0.map { FrameWarp(homography: $0, flow: nil) } }
        if options.align && options.tileAlign {
            let others = frames.indices.filter { $0 != reference && use[$0] }
            // Compared below every frame's clip, in the reference's units.
            let limit = 0.9 * 65535 / max(others.map { gain[$0] }.max() ?? 1, 1)
            let refPyramid = TileAlignment.pyramid(frames[reference], limit: limit)
            let noise = TileAlignment.noise(refPyramid.levels[0])
            for k in others {
                let h = warps[k] ?? matrix_identity_float3x3
                let pyramid = TileAlignment.pyramid(frames[k], homography: h, gain: gain[k], limit: limit)
                let flow = TileAlignment.flow(reference: refPyramid, frame: pyramid, noise: noise)
                frameWarps[k] = FrameWarp(homography: h, flow: flow)
                warped[k] = grids[k].warped(by: frameWarps[k], into: grids[reference])
                let spread = flow.spread
                report.append(String(format: "frame %d: tile shifts median %.2f px, 90th percentile %.2f px", k, spread.median, spread.p90))
            }
        }

        // 5. Agreement per block, from each frame's own measured noise.
        // Then the spread of the per-pixel test (the block spread where too few pixels qualify).
        var blocks = [HDRMerger.GridWeights?](repeating: nil, count: frames.count)
        var sigmas = [Float](repeating: minSigma, count: frames.count)
        for k in frames.indices where k != reference && use[k] {
            let (weights, sigma) = blockWeights(warped, k, gain: gain, light: light, reference: reference,
                                                darkest: darkest, options: options)
            blocks[k] = weights
            let pixel = pixelNoise(frames[k], warp: frameWarps[k], gain: gain[k], reference: frames[reference], blocks: weights)
            // The block spread is of 8×8 means; the per-pixel test uses 3×3 means, √(64/9) noisier.
            sigmas[k] = pixel > 0 ? pixel : sigma.max() * 8 / 3
            let kept = weights.weights.reduce(0, +) / Float(max(weights.weights.count, 1))
            report.append(String(format: "frame %d: %+.2f stops, %.1f× light, block noise %.4f/%.4f/%.4f, %.0f %% agrees",
                                 k, log2(gain[k]), light[k], sigma.x, sigma.y, sigma.z, kept * 100))
        }

        let crop = HDRMerger.coverage(frames.indices.map { use[$0] ? warps[$0] : nil }, width: w, height: h)

        // 3, 4, 6. Weight and combine into half floats, camera-native, in units of the
        // reference's saturation.
        var merged = [Float16](repeating: 0, count: w * h * 3)
        let strips = (h + strip - 1) / strip
        var stats = [StripStats](repeating: StripStats(), count: strips)
        do {
            let context = Context(frames: frames, use: use, warps: frameWarps, gain: gain, light: light, blocks: blocks,
                                  sigma: sigmas, reference: reference, darkest: darkest, crop: crop, options: options)
            merged.withUnsafeMutableBufferPointer { dst in
                stats.withUnsafeMutableBufferPointer { stats in
                    let dst = SendableBox(dst), stats = SendableBox(stats)
                    DispatchQueue.concurrentPerform(iterations: strips) { s in
                        stats.value[s] = mergeStrip(rows: s * strip..<min(h, (s + 1) * strip), context, out: dst.value)
                    }
                }
            }
        }
        frames = []
        if options.cleanup {
            merged = ColorCleanup.clean(merged, width: w, height: h, whiteBalance: ref.wb)
        }
        let scale = normalize(&merged, width: w)

        let total = stats.reduce(StripStats()) { $0.adding($1) }
        let average = total.pixels > 0 ? total.weight / Float(total.pixels) : 1
        let used = use.filter { $0 }.count
        let usedLight = light.indices.filter { use[$0] }.map { light[$0] }
        let range = log2((usedLight.max() ?? 1) / (usedLight.min() ?? 1))
        report.append(String(format: "%d frames, %.2f frames of light on average (noise ÷ %.2f), +%.1f stops range",
                             used, average, average.squareRoot(), range))
        var image = LinearImage(width: w, height: h, samples: .half(merged), crop: crop, wb: ref.wb, camXYZ: ref.camXYZ,
                                make: ref.make, model: ref.model, properties: ref.properties)
        image.light = average
        return MergedImage(image: image, scale: scale, report: report, framesUsed: used, averageLight: average,
                           rangeStops: range)
    }

    /// Scales the brightest value to 1.0 (measured after the cleanup: it keeps luminance but
    /// can raise a single channel, which would otherwise clip at the DNG's WhiteLevel).
    /// Returns what 1.0 now is, in units of the reference's saturation.
    private static func normalize(_ px: inout [Float16], width w: Int) -> Float {
        let rows = strip * w * 3
        let strips = (px.count + rows - 1) / rows
        var peaks = [Float](repeating: 0, count: strips)
        px.withUnsafeMutableBufferPointer { px in
            peaks.withUnsafeMutableBufferPointer { peaks in
                let px = SendableBox(px), peaks = SendableBox(peaks)
                DispatchQueue.concurrentPerform(iterations: strips) { s in
                    var m: Float = 0
                    for i in s * rows..<min(px.value.count, (s + 1) * rows) { m = max(m, Float(px.value[i])) }
                    peaks.value[s] = m
                }
            }
        }
        let peak = max(peaks.max() ?? 0, 1e-6)
        let scale = Float16(1 / peak)
        px.withUnsafeMutableBufferPointer { px in
            let px = SendableBox(px)
            DispatchQueue.concurrentPerform(iterations: strips) { s in
                for i in s * rows..<min(px.value.count, (s + 1) * rows) { px.value[i] *= scale }
            }
        }
        return peak
    }

    // MARK: Agreement

    /// A ramp from 1 (|z| ≤ start) to 0 (|z| ≥ end).
    @inline(__always)
    static func ramp(_ z: Float, start: Float, end: Float) -> Float {
        min(max((end - abs(z)) / (end - start), 0), 1)
    }

    /// How much noisier a difference to the anchor is than one to the reference (what each
    /// frame's spread was measured against), at `level` (0…1 of the reference's clip): each
    /// frame's normalized variance is (e·L + R) / e² for e× the reference's light.
    static func noiseRatio(level: Float, anchor: Float, frame: Float) -> Float {
        func variance(_ e: Float) -> Float { (e * level + noiseFloor) / (e * e) }
        return ((variance(anchor) + variance(frame)) / (variance(1) + variance(frame))).squareRoot()
    }

    /// Robust standard deviation: 1.4826 × the median absolute value (the values are
    /// differences, centred on zero). Zero for an empty list.
    static func robustSigma(_ values: [Float]) -> Float {
        1.4826 * percentile(values.map(abs), 0.5)
    }

    /// Per block, how much frame `k` (warped into the reference grid) agrees with the anchor
    /// (the reference; the darkest frame where the reference is clipped), per channel, in units
    /// of the noise measured over the whole frame. Blocks that can't be compared (the frame
    /// clipped there) are left to the per-pixel weights. Grown by one block.
    static func blockWeights(_ grids: [HDRMerger.LowRes], _ k: Int, gain: [Float], light: [Float], reference: Int,
                             darkest: Int, options: Options) -> (HDRMerger.GridWeights, SIMD3<Float>) {
        let r = grids[reference], f = grids[k]
        let n = r.lum.count
        func z(_ anchor: Int, _ i: Int) -> SIMD3<Float> {
            var d = SIMD3<Float>.zero
            for c in 0..<3 {
                let a = grids[anchor].rgb[i * 3 + c] / gain[anchor], v = f.rgb[i * 3 + c] / gain[k]
                d[c] = (v - a) / max(a, noiseFloor).squareRoot()
            }
            return d
        }
        // Against the anchor of each block, in reference terms (a difference to the darkest frame
        // is noisier by `noiseRatio`), so frames are measured even where the reference clips.
        func anchor(_ i: Int) -> Int? {
            let a = r.clipped[i] ? darkest : reference
            guard a != k, f.valid[i], !f.clipped[i], grids[a].valid[i], !grids[a].clipped[i] else { return nil }
            return a
        }
        func scaled(_ a: Int, _ i: Int) -> SIMD3<Float> {
            guard a != reference else { return z(a, i) }
            let level = max(grids[a].lum[i] / gain[a], 0)
            return z(a, i) / noiseRatio(level: level, anchor: light[a], frame: light[k])
        }
        var samples: [[Float]] = [[], [], []]
        for i in stride(from: 0, to: n, by: 3) {
            guard let a = anchor(i) else { continue }
            let d = scaled(a, i)
            for c in 0..<3 { samples[c].append(d[c]) }
        }
        // Too little to measure against (a frame that overlaps the anchors almost nowhere):
        // no block test for it.
        let sigma = samples[0].count < 50 ? SIMD3<Float>(repeating: .infinity)
            : simd_max(SIMD3(robustSigma(samples[0]), robustSigma(samples[1]), robustSigma(samples[2])),
                       SIMD3(repeating: minSigma))
        let agree = { ramp($0, start: options.ghostStart, end: options.ghostEnd) }
        var keep = [Float](repeating: 1, count: n)
        for i in 0..<n {
            guard f.valid[i] else { keep[i] = 0; continue }
            guard let a = anchor(i) else { continue }
            let s = scaled(a, i) / sigma
            keep[i] = min(agree(s.x), agree(s.y), agree(s.z))
        }
        // Minimum over 3×3: a max filter of the complement.
        let grown = HDRMerger.dilate(keep.map { 1 - $0 }, width: r.gw, height: r.gh, radius: 1).map { 1 - $0 }
        return (HDRMerger.GridWeights(gw: r.gw, gh: r.gh, weights: grown), sigma)
    }

    /// The spread of the per-pixel test statistic for `frame`: 3×3 luminance-average
    /// differences to the reference, over √(reference level), sampled on a sparse grid where
    /// the block test found agreement and neither is near clip (so motion doesn't inflate it).
    /// Falls back to the block spread when too few samples qualify.
    static func pixelNoise(_ frame: XTransImage, warp: FrameWarp?, gain: Float, reference: XTransImage,
                           blocks: HDRMerger.GridWeights) -> Float {
        let w = reference.width, h = reference.height
        var samples: [Float] = []
        samples.reserveCapacity((w / 16) * (h / 16))
        frame.pixels.withUnsafeBufferPointer { fp in
            reference.pixels.withUnsafeBufferPointer { rp in
                for y in stride(from: 8, to: h - 8, by: 16) {
                    for x in stride(from: 8, to: w - 8, by: 16) where blocks.value(x: x, y: y) >= 0.9 {
                        var rs: Float = 0, fs: Float = 0, ok = true
                        for dy in -1...1 {
                            for dx in -1...1 {
                                let i = ((y + dy) * w + x + dx) * 3
                                rs += HDRMerger.lum(Float(rp[i]), Float(rp[i + 1]), Float(rp[i + 2]))
                                guard let v = HDRMerger.sample(fp, w, h, warp, x + dx, y + dy) else { ok = false; continue }
                                fs += HDRMerger.lum(v.x, v.y, v.z)
                            }
                        }
                        guard ok else { continue }
                        let a = rs / 9 / 65535, recorded = fs / 9 / 65535, v = recorded / gain
                        guard a < 0.8, recorded < 0.8 else { continue }
                        samples.append((v - a) / max(a, noiseFloor).squareRoot())
                    }
                }
            }
        }
        return samples.count >= 50 ? max(robustSigma(samples), minSigma) : 0
    }

    // MARK: Strips

    private struct Context {
        let frames: [XTransImage]
        let use: [Bool]
        let warps: [FrameWarp?]
        let gain: [Float]
        let light: [Float]
        let blocks: [HDRMerger.GridWeights?]
        /// Per frame, the spread of the per-pixel test.
        let sigma: [Float]
        let reference: Int
        let darkest: Int
        let crop: (x: Int, y: Int, width: Int, height: Int)
        let options: Options
    }

    /// Weight behind the pixels the reference shows (unclipped, inside the crop), to report the
    /// noise reduction.
    private struct StripStats {
        var weight: Float = 0
        var pixels = 0
        func adding(_ o: StripStats) -> StripStats { StripStats(weight: weight + o.weight, pixels: pixels + o.pixels) }
    }

    /// One strip's window of every frame, flat (frame k's pixel o at k·n + o): warped values
    /// normalized to the reference's exposure (3 per pixel), the 3×3 luminance mean over the
    /// pixels inside (−1 if none), the saturation weight, and whether the pixel is inside.
    private struct Window {
        var values: [Float]
        var box: [Float]
        var unclipped: [Float]
        var inside: [Bool]
    }

    private static func window(_ c: Context, top: Int, bottom: Int) -> Window {
        let frames = c.frames, options = c.options
        let w = frames[c.reference].width, h = frames[c.reference].height
        let rows = bottom - top, n = rows * w
        var win = Window(values: [Float](repeating: 0, count: frames.count * n * 3),
                         box: [Float](repeating: -1, count: frames.count * n),
                         unclipped: [Float](repeating: 0, count: frames.count * n),
                         inside: [Bool](repeating: false, count: frames.count * n))
        var lum = [Float](repeating: 0, count: n), count = [Float](repeating: 0, count: n)
        var m = [Float](repeating: 1, count: n)
        var rowSum = [Float](repeating: 0, count: n), rowCount = [Float](repeating: 0, count: n)
        for k in frames.indices where c.use[k] {
            let g = c.gain[k], base = k * n
            for i in 0..<n { lum[i] = 0; count[i] = 0; m[i] = 1 }
            frames[k].pixels.withUnsafeBufferPointer { px in
                for y in top..<bottom {
                    for x in 0..<w {
                        guard let s = HDRMerger.sample(px, w, h, c.warps[k], x, y) else { continue }
                        let o = (y - top) * w + x, v = s / g
                        win.values[(base + o) * 3] = v.x
                        win.values[(base + o) * 3 + 1] = v.y
                        win.values[(base + o) * 3 + 2] = v.z
                        win.inside[base + o] = true
                        lum[o] = HDRMerger.lum(v.x, v.y, v.z)
                        count[o] = 1
                        m[o] = s.max() / 65535
                    }
                }
            }
            // 3×3 means as running sums: across each row, then down.
            for y in 0..<rows {
                for x in 0..<w {
                    let o = y * w + x
                    var s = lum[o], c = count[o]
                    if x > 0 { s += lum[o - 1]; c += count[o - 1] }
                    if x < w - 1 { s += lum[o + 1]; c += count[o + 1] }
                    rowSum[o] = s; rowCount[o] = c
                }
            }
            for y in 0..<rows {
                for x in 0..<w {
                    let o = y * w + x
                    var s = rowSum[o], c = rowCount[o]
                    if y > 0 { s += rowSum[o - w]; c += rowCount[o - w] }
                    if y < rows - 1 { s += rowSum[o + w]; c += rowCount[o + w] }
                    if c > 0 { win.box[base + o] = s / c }
                }
            }
            let dilated = HDRMerger.dilate(m, width: w, height: rows, radius: 2)
            for o in 0..<n { win.unclipped[base + o] = ramp(dilated[o], start: options.saturationStart, end: options.saturationEnd) }
        }
        return win
    }

    /// Merges `rows` into `out` (camera-native half floats, 1.0 = the reference's saturation).
    private static func mergeStrip(rows: Range<Int>, _ c: Context, out: UnsafeMutableBufferPointer<Float16>) -> StripStats {
        let options = c.options, ref = c.frames[c.reference]
        let w = ref.width, h = ref.height
        // Two rows of margin: the saturation dilation (2 px) and the 3×3 means.
        let top = max(0, rows.lowerBound - 2), bottom = min(h, rows.upperBound + 2)
        let n = (bottom - top) * w
        let win = window(c, top: top, bottom: bottom)
        let native = SIMD3(ref.wb[0], ref.wb[1], ref.wb[2]) * 65535
        let used = c.frames.indices.filter { c.use[$0] }
        var stats = StripStats()
        win.values.withUnsafeBufferPointer { values in
        win.box.withUnsafeBufferPointer { box in
        win.unclipped.withUnsafeBufferPointer { unclipped in
        win.inside.withUnsafeBufferPointer { inside in
            func value(_ k: Int, _ o: Int) -> SIMD3<Float> {
                let i = (k * n + o) * 3
                return SIMD3(values[i], values[i + 1], values[i + 2])
            }
            for y in rows {
                for x in 0..<w {
                    let o = (y - top) * w + x
                    // The anchor: the reference, or the darkest frame where the reference nears clip.
                    let refWeight = unclipped[c.reference * n + o]
                    let anchor = refWeight >= 0.5 || !inside[c.darkest * n + o] ? c.reference : c.darkest
                    let anchorBox = box[anchor * n + o]
                    guard anchorBox >= 0 else { continue }
                    let level = anchorBox / 65535
                    let anchorNoise = max(level, noiseFloor).squareRoot()
                    let anchorUnclipped = unclipped[anchor * n + o] > 0
                    var sum = SIMD3<Float>.zero, total: Float = 0
                    for k in used where inside[k * n + o] {
                        var weight = unclipped[k * n + o]
                        guard weight > 0 else { continue }
                        // Inverse variance relative to the reference: e²(L + R) / (eL + R).
                        let e = c.light[k]
                        weight *= e * e * (level + noiseFloor) / (e * level + noiseFloor)
                        if k != anchor {
                            if let b = c.blocks[k] { weight *= b.value(x: x, y: y) }
                            guard weight > 0 else { continue }
                            // Per pixel against the anchor, where both are unclipped. Not for the
                            // reference (it's what every spread was measured against): where it
                            // nears clip its saturation weight decides.
                            if k != c.reference, anchorUnclipped, box[k * n + o] >= 0 {
                                var z = (box[k * n + o] - anchorBox) / 65535 / anchorNoise / c.sigma[k]
                                if anchor != c.reference {
                                    z /= noiseRatio(level: level, anchor: c.light[anchor], frame: c.light[k])
                                }
                                weight *= ramp(z, start: options.pixelStart, end: options.pixelEnd)
                            }
                            guard weight > 0 else { continue }
                        }
                        sum += weight * value(k, o)
                        total += weight
                    }
                    let result: SIMD3<Float>
                    if total > 1e-6 {
                        result = sum / total
                    } else if inside[c.darkest * n + o] {
                        result = value(c.darkest, o) // clipped everywhere: the shortest exposure
                    } else {
                        result = value(c.reference, o)
                    }
                    if refWeight >= 0.5, x >= c.crop.x, x < c.crop.x + c.crop.width, y >= c.crop.y, y < c.crop.y + c.crop.height {
                        stats.weight += total
                        stats.pixels += 1
                    }
                    let v = result / native
                    let i = (y * w + x) * 3
                    out[i] = Float16(v.x); out[i + 1] = Float16(v.y); out[i + 2] = Float16(v.z)
                }
            }
        }
        }
        }
        }
        return stats
    }
}
