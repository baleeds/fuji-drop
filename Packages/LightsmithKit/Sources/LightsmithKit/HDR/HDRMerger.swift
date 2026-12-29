import CoreGraphics
import Foundation
import simd
import Vision

/// Linear camera-native RGB with what a linear DNG needs: a merge (half floats, 1.0 = the
/// brightest value) or a single frame (16-bit integers, 65535 = sensor saturation).
public struct LinearImage: @unchecked Sendable {
    public enum Samples: Sendable {
        case half([Float16])
        case integer([UInt16])

        var isFloat: Bool { if case .half = self { return true } else { return false } }
    }

    public var width: Int
    public var height: Int
    /// Interleaved camera-native RGB (not white-balanced).
    public var samples: Samples
    /// The DNG's default crop (pixels).
    public var crop: (x: Int, y: Int, width: Int, height: Int)
    /// As-shot white-balance multipliers (R, G, B).
    public var wb: [Float]
    /// XYZ (D65) → camera, 3×3 row-major.
    public var camXYZ: [Float]
    public var make: String
    public var model: String
    /// ImageIO properties of the source (reference) RAF, for EXIF.
    public var properties: [String: Any]
    /// A merge's light behind each pixel, in reference frames (1: one frame): its noise is
    /// the reference's ÷ √ of it. Written into the DNG (`DNGWriter`) for the editor's detail.
    public var light: Float = 1

    public init(width: Int, height: Int, samples: Samples, crop: (x: Int, y: Int, width: Int, height: Int),
                wb: [Float], camXYZ: [Float], make: String, model: String, properties: [String: Any]) {
        self.width = width
        self.height = height
        self.samples = samples
        self.crop = crop
        self.wb = wb
        self.camXYZ = camXYZ
        self.make = make
        self.model = model
        self.properties = properties
    }
}

/// A merged group of frames: half floats, 1.0 = the brightest value, ready for a linear DNG.
public struct MergedImage: Sendable {
    /// The merged pixels, with the reference frame's white balance, colour matrix and
    /// metadata, and the default crop set to the area every frame covers.
    public var image: LinearImage
    /// What 1.0 in the pixels is, in units of the reference frame's sensor saturation: the
    /// merge divided by this. log2 of it is roughly how much darker the merged data renders
    /// than the reference frame at the same exposure.
    public var scale: Float
    /// One line per frame (scale, shift), for the log.
    public var report: [String]
    /// Frames that took part, the reference included.
    public var framesUsed: Int
    /// Light behind each pixel the reference shows, in reference frames (inside the crop):
    /// its square root is how much less noise the merge has than the reference alone.
    public var averageLight: Float
    /// Stops between the brightest and darkest frame used: range gained over one frame.
    public var rangeStops: Float

    public var pixels: [Float16] {
        if case .half(let px) = image.samples { return px }
        return []
    }

    /// Past this many stops above the reference's saturation, the DNG keeps half floats. An
    /// X-T1 bracket (±1 stop around the middle frame) needs 1.
    public static let maxIntegerHeadroom = 4

    /// Whole stops above the reference's saturation the DNG's integers keep room for: the
    /// merge's peak, rounded up (0 when nothing is brighter than the reference's clip).
    public var headroom: Int { max(0, Int((log2(scale) - 0.001).rounded(.up))) }

    /// The merge as the DNG stores it: 16-bit integers with lossless JPEG, 65535 = 2^`headroom`
    /// × the reference's saturation, unless `headroom` is past `maxIntegerHeadroom`. About half
    /// the size of uncompressed half floats (Core Image reads no compressed float DNG), and
    /// within 0.06 of 255 levels of them on average when rendered, 1.3 at the 99.9th percentile
    /// pushed +3 EV (`MergeOutputProbeTests`, Dec 7, 2026). `white` is the DNG's 1.0 in units of
    /// the reference's saturation.
    public func stored() -> (image: LinearImage, white: Float, compression: DNGWriter.Compression) {
        guard headroom <= Self.maxIntegerHeadroom, let ints = integers(headroom: headroom) else {
            return (image, scale, .none)
        }
        return (ints, Float(1 << headroom), .losslessJPEG)
    }

    /// The half floats as 16-bit integers, 65535 = 2^`headroom` × the reference's saturation,
    /// brighter values clipped (nil if the samples aren't half floats). `stored` uses
    /// `self.headroom`; `MergeOutputProbeTests` tries others.
    public func integers(headroom: Int) -> LinearImage? {
        guard case .half(let px) = image.samples else { return nil }
        let white = Float(1 << headroom)
        let k = scale / white * 65535
        var ints = [UInt16](repeating: 0, count: px.count)
        let chunk = 1 << 18
        ints.withUnsafeMutableBufferPointer { dst in
            px.withUnsafeBufferPointer { src in
                let dst = SendableBox(dst), src = SendableBox(src)
                DispatchQueue.concurrentPerform(iterations: (px.count + chunk - 1) / chunk) { c in
                    for i in c * chunk..<min(src.value.count, (c + 1) * chunk) {
                        dst.value[i] = UInt16(min(max((Float(src.value[i]) * k).rounded(), 0), 65535))
                    }
                }
            }
        }
        var out = image
        out.samples = .integer(ints)
        return out
    }
}

/// Parts shared by the merge (`FrameMerger`): alignment, the 8× smaller block grid, warped
/// sampling, coverage and the image types a merge writes.
public enum HDRMerger {
    /// Lowres grid block size (pixels).
    static let block = 8

    /// Luminance of white-balanced RGB, the one the block grid, alignment and the merge's
    /// agreement tests all measure.
    @inline(__always)
    static func lum(_ r: Float, _ g: Float, _ b: Float) -> Float { (r + 2 * g + b) / 4 }

    // MARK: Brightness and alignment

    /// Sampling transforms (reference pixel → frame pixel) from Vision homographies on half-size
    /// luminance, nil for the reference, for shifts under `minShift` (tripod) and for failed or
    /// implausible alignments. Plus one log line per frame.
    static func align(_ frames: [XTransImage], reference: Int, gain: [Float], typical: Float,
                      minShift: Float) -> (warps: [simd_float3x3?], report: [String]) {
        let w = frames[reference].width, h = frames[reference].height
        var warps = [simd_float3x3?](repeating: nil, count: frames.count)
        var report: [String] = []
        let refGray = halfGray(frames[reference], gain: 1, exposureLevel: typical)
        for k in frames.indices where k != reference {
            let gray = halfGray(frames[k], gain: gain[k], exposureLevel: typical)
            if let refGray, let gray, let m = homography(floating: gray, reference: refGray) {
                let shift = maxShift(m, width: w, height: h)
                // A handheld bracket moves tens of pixels; a shift of a tenth of the frame
                // (or a non-finite one) is Vision failing on a low-texture or moving scene.
                let plausible = shift.isFinite && shift <= Float(max(w, h)) / 10
                if plausible, shift >= minShift { warps[k] = m }
                report.append(String(format: "frame %d: shift %.1f px%@", k, shift,
                                     plausible ? (warps[k] == nil ? " (ignored)" : "") : " (implausible, merged unaligned)"))
            } else {
                report.append("frame \(k): alignment failed, merged unaligned")
            }
        }
        return (warps, report)
    }

    /// A frame's brightness relative to the reference: the median ratio of block luminances
    /// over mid-tones unclipped in both (`frame` already warped into the reference's
    /// geometry). Nil with too few such blocks.
    static func measuredGain(_ frame: LowRes, against r: LowRes) -> Float? {
        var ratios: [Float] = []
        for i in r.lum.indices where !frame.clipped[i] && !r.clipped[i] && frame.valid[i] {
            let x = frame.lum[i], y = r.lum[i]
            if x > 0.02, x < 0.6, y > 0.02, y < 0.6 { ratios.append(x / y) }
        }
        guard ratios.count > 200 else { return nil }
        ratios.sort()
        return ratios[ratios.count / 2]
    }

    /// Level treated as clipped (0…65535).
    static let clip: Float = 0.95 * 65535

    /// A frame's pixel at reference position (x, y), through `warp` (`bicubic`); nil outside the
    /// frame.
    @inline(__always)
    static func sample(_ px: UnsafeBufferPointer<UInt16>, _ w: Int, _ h: Int, _ warp: simd_float3x3?,
                       _ x: Int, _ y: Int) -> SIMD3<Float>? {
        guard let warp else {
            let i = (y * w + x) * 3
            return SIMD3(Float(px[i]), Float(px[i + 1]), Float(px[i + 2]))
        }
        return sample(px, w, h, FrameWarp(homography: warp, flow: nil), x, y)
    }

    /// A frame's pixel at reference position (x, y), through `warp` (homography and tile
    /// shifts, `bicubic`); nil outside the frame.
    @inline(__always)
    static func sample(_ px: UnsafeBufferPointer<UInt16>, _ w: Int, _ h: Int, _ warp: FrameWarp?,
                       _ x: Int, _ y: Int) -> SIMD3<Float>? {
        guard let warp else {
            let i = (y * w + x) * 3
            return SIMD3(Float(px[i]), Float(px[i + 1]), Float(px[i + 2]))
        }
        let p = warp.map(Float(x), Float(y))
        guard p.x >= 0, p.y >= 0, p.x <= Float(w - 1), p.y <= Float(h - 1) else { return nil }
        return bicubic(px, w, h, p.x, p.y)
    }

    /// Catmull-Rom weights for the four pixels around a point `t` (0…1) past the second.
    @inline(__always)
    static func cubicWeights(_ t: Float) -> SIMD4<Float> {
        let t2 = t * t, t3 = t2 * t
        return 0.5 * SIMD4(-t3 + 2 * t2 - t, 3 * t3 - 5 * t2 + 2, -3 * t3 + 4 * t2 + t, t3 - t2)
    }

    /// Catmull-Rom bicubic sampling at (x, y), edges repeated, clamped to the 16-bit range (it
    /// overshoots a little at edges). Bilinear blurred: detail at a quarter cycle per pixel kept
    /// 81 % on average over sub-pixel offsets (71 % at a half pixel), and a merge is mostly warped
    /// frames (a −1/0/+1 bracket's +1 frame alone counts twice the reference); this keeps 94 %
    /// (88 %). The finest detail (½ cycle per pixel): 50 % → 62 %. Exact at whole pixels.
    @inline(__always)
    static func bicubic(_ px: UnsafeBufferPointer<UInt16>, _ w: Int, _ h: Int,
                        _ x: Float, _ y: Float) -> SIMD3<Float> {
        let x0 = Int(x.rounded(.down)), y0 = Int(y.rounded(.down))
        let wx = cubicWeights(x - Float(x0)), wy = cubicWeights(y - Float(y0))
        var sum = SIMD3<Float>.zero
        for j in 0..<4 {
            let row = min(max(y0 - 1 + j, 0), h - 1) * w
            var across = SIMD3<Float>.zero
            for i in 0..<4 {
                let k = (row + min(max(x0 - 1 + i, 0), w - 1)) * 3
                across += wx[i] * SIMD3(Float(px[k]), Float(px[k + 1]), Float(px[k + 2]))
            }
            sum += wy[j] * across
        }
        return simd_clamp(sum, SIMD3(repeating: 0), SIMD3(repeating: 65535))
    }

    /// Max filter with a (2r+1)² square, separable, clamped at the edges.
    static func dilate(_ m: [Float], width: Int, height: Int, radius: Int) -> [Float] {
        var tmp = m
        for y in 0..<height {
            for x in 0..<width {
                var v: Float = 0
                for dx in -radius...radius { v = max(v, m[y * width + min(max(x + dx, 0), width - 1)]) }
                tmp[y * width + x] = v
            }
        }
        var out = tmp
        for y in 0..<height {
            for x in 0..<width {
                var v: Float = 0
                for dy in -radius...radius { v = max(v, tmp[min(max(y + dy, 0), height - 1) * width + x]) }
                out[y * width + x] = v
            }
        }
        return out
    }

    // MARK: Low-resolution grid

    /// Block averages of a frame (white-balanced RGB and luminance, 0…1 of clip) and which
    /// blocks have a clipped pixel. Used for the exposure refinement and the ghost masks.
    struct LowRes {
        let gw: Int, gh: Int
        var lum: [Float]
        /// 3 per block.
        var rgb: [Float]
        var clipped: [Bool]
        var valid: [Bool]

        init(_ f: XTransImage) {
            let b = HDRMerger.block
            gw = max(1, f.width / b); gh = max(1, f.height / b)
            var rgb = [Float](repeating: 0, count: gw * gh * 3)
            var clipped = [Bool](repeating: false, count: gw * gh)
            let gw = gw, gh = gh
            let clip = UInt16(HDRMerger.clip)
            rgb.withUnsafeMutableBufferPointer { m in
                clipped.withUnsafeMutableBufferPointer { c in
                    f.pixels.withUnsafeBufferPointer { px in
                        let m = SendableBox(m), c = SendableBox(c)
                        DispatchQueue.concurrentPerform(iterations: gh) { by in
                            for bx in 0..<gw {
                                var sum = SIMD3<Float>(repeating: 0)
                                var anyClip = false
                                for y in by * b..<(by + 1) * b {
                                    for x in bx * b..<(bx + 1) * b {
                                        let i = (y * f.width + x) * 3
                                        let r = px[i], g = px[i + 1], bl = px[i + 2]
                                        if max(r, g, bl) >= clip { anyClip = true }
                                        sum += SIMD3(Float(r), Float(g), Float(bl))
                                    }
                                }
                                sum /= Float(b * b) * 65535
                                let o = by * gw + bx
                                m.value[o * 3] = sum.x; m.value[o * 3 + 1] = sum.y; m.value[o * 3 + 2] = sum.z
                                c.value[o] = anyClip
                            }
                        }
                    }
                }
            }
            self.rgb = rgb
            self.lum = (0..<gw * gh).map { HDRMerger.lum(rgb[$0 * 3], rgb[$0 * 3 + 1], rgb[$0 * 3 + 2]) }
            self.clipped = clipped
            valid = [Bool](repeating: true, count: gw * gh)
        }

        /// The median block luminance, to set the brightness of the alignment images.
        var typical: Float {
            let sorted = lum.sorted()
            return sorted.isEmpty ? 0.18 : max(sorted[sorted.count / 2], 1e-4)
        }

        /// This grid resampled into `reference`'s geometry (nearest block) through `warp`.
        func warped(by warp: FrameWarp?, into reference: LowRes) -> LowRes {
            guard let warp else { return self }
            var out = self
            let b = Float(HDRMerger.block)
            for by in 0..<gh {
                for bx in 0..<gw {
                    let p = warp.map((Float(bx) + 0.5) * b, (Float(by) + 0.5) * b)
                    let sx = Int((p.x / b).rounded(.down)), sy = Int((p.y / b).rounded(.down))
                    let o = by * gw + bx
                    guard sx >= 0, sy >= 0, sx < gw, sy < gh else {
                        out.valid[o] = false
                        continue
                    }
                    let so = sy * gw + sx
                    out.lum[o] = lum[so]
                    out.rgb[o * 3] = rgb[so * 3]; out.rgb[o * 3 + 1] = rgb[so * 3 + 1]; out.rgb[o * 3 + 2] = rgb[so * 3 + 2]
                    out.clipped[o] = clipped[sy * gw + sx]
                    out.valid[o] = true
                }
            }
            return out
        }
    }

    /// Weights on the 8× smaller grid (ghost masks, shadow zones), upsampled bilinearly when read.
    struct GridWeights {
        let gw: Int, gh: Int
        let weights: [Float]

        func value(x: Int, y: Int) -> Float {
            let b = Float(HDRMerger.block)
            let gx = min(max((Float(x) + 0.5) / b - 0.5, 0), Float(gw - 1))
            let gy = min(max((Float(y) + 0.5) / b - 0.5, 0), Float(gh - 1))
            let x0 = min(Int(gx), gw - 2 < 0 ? 0 : gw - 2), y0 = min(Int(gy), gh - 2 < 0 ? 0 : gh - 2)
            let x1 = min(x0 + 1, gw - 1), y1 = min(y0 + 1, gh - 1)
            let fx = gx - Float(x0), fy = gy - Float(y0)
            let top = weights[y0 * gw + x0] * (1 - fx) + weights[y0 * gw + x1] * fx
            let bottom = weights[y1 * gw + x0] * (1 - fx) + weights[y1 * gw + x1] * fx
            return top * (1 - fy) + bottom * fy
        }
    }

    // MARK: Alignment

    /// Half-size gray image of a frame for Vision: luminance normalized to the reference
    /// exposure, brightened so the scene's median sits near mid-grey, gamma-encoded.
    static func halfGray(_ f: XTransImage, gain: Float, exposureLevel: Float) -> CGImage? {
        let hw = f.width / 2, hh = f.height / 2
        guard hw > 16, hh > 16 else { return nil }
        let k = 0.18 / exposureLevel / gain / (4 * 4 * 65535)
        var gray = [UInt8](repeating: 0, count: hw * hh)
        gray.withUnsafeMutableBufferPointer { out in
            f.pixels.withUnsafeBufferPointer { px in
                let out = SendableBox(out)
                DispatchQueue.concurrentPerform(iterations: hh) { y in
                    for x in 0..<hw {
                        var s: Float = 0
                        for dy in 0..<2 {
                            for dx in 0..<2 {
                                let i = ((2 * y + dy) * f.width + 2 * x + dx) * 3
                                s += Float(px[i]) + 2 * Float(px[i + 1]) + Float(px[i + 2])
                            }
                        }
                        out.value[y * hw + x] = UInt8(min(max((s * k).squareRoot(), 0), 1) * 255)
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(gray) as CFData) else { return nil }
        return CGImage(width: hw, height: hh, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: hw,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// The sampling transform (full-resolution reference pixel → floating pixel, top-left
    /// origin) from a Vision homography between half-size images.
    ///
    /// Vision's `warpTransform` maps the floating image onto the reference in bottom-left
    /// origin coordinates (checked with a synthetic shift). So: pixel centre → half size →
    /// flip y → inverse warp → flip back → full size → pixel index.
    static func homography(floating: CGImage, reference: CGImage) -> simd_float3x3? {
        let request = VNHomographicImageRegistrationRequest(targetedCGImage: floating, options: [:])
        let handler = VNImageRequestHandler(cgImage: reference, options: [:])
        guard (try? handler.perform([request])) != nil,
              let observation = request.results?.first as? VNImageHomographicAlignmentObservation else { return nil }
        let warp = observation.warpTransform
        guard abs(warp.determinant) > 1e-6 else { return nil }
        let hh = Float(reference.height)
        // Column-major simd matrices: init(rows:) for readability.
        let toHalf = simd_float3x3(rows: [SIMD3(0.5, 0, 0.25), SIMD3(0, 0.5, 0.25), SIMD3(0, 0, 1)]) // (x+0.5)/2
        let flip = simd_float3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, -1, hh), SIMD3(0, 0, 1)])
        let toFull = simd_float3x3(rows: [SIMD3(2, 0, -0.5), SIMD3(0, 2, -0.5), SIMD3(0, 0, 1)]) // 2x − 0.5
        return toFull * flip * warp.inverse * flip * toHalf
    }

    /// Largest displacement of the corners and centre under a sampling transform.
    static func maxShift(_ m: simd_float3x3, width: Int, height: Int) -> Float {
        let w = Float(width - 1), h = Float(height - 1)
        return [SIMD2<Float>(0, 0), SIMD2(w, 0), SIMD2(0, h), SIMD2(w, h), SIMD2(w / 2, h / 2)].map { p in
            let q = m * SIMD3(p.x, p.y, 1)
            guard q.z > 1e-6 else { return Float.infinity } // corner behind the projection
            return simd_length(SIMD2(q.x / q.z, q.y / q.z) - p)
        }.max() ?? 0
    }

    /// The rectangle of reference pixels every frame covers (conservative, from the corners).
    static func coverage(_ warps: [simd_float3x3?], width: Int, height: Int) -> (x: Int, y: Int, width: Int, height: Int) {
        if warps.allSatisfy({ $0 == nil }) { return (0, 0, width, height) }
        var x0: Float = 0, y0: Float = 0, x1 = Float(width - 1), y1 = Float(height - 1)
        for case let m? in warps {
            // Where the frame's own corners land in the reference.
            let inv = m.inverse
            func land(_ x: Float, _ y: Float) -> SIMD2<Float> {
                let q = inv * SIMD3(x, y, 1)
                return SIMD2(q.x / q.z, q.y / q.z)
            }
            let w = Float(width - 1), h = Float(height - 1)
            let tl = land(0, 0), tr = land(w, 0), bl = land(0, h), br = land(w, h)
            x0 = max(x0, tl.x, bl.x); x1 = min(x1, tr.x, br.x)
            y0 = max(y0, tl.y, tr.y); y1 = min(y1, bl.y, br.y)
        }
        // Never trust the corners blindly: no frame left, or a degenerate result, keeps the
        // whole frame rather than an empty or out-of-range crop.
        let full = (x: 0, y: 0, width: width, height: height)
        guard [x0, y0, x1, y1].allSatisfy(\.isFinite) else { return full }
        x0 = max(x0, 0); y0 = max(y0, 0)
        x1 = min(x1, Float(width - 1)); y1 = min(y1, Float(height - 1))
        guard x1 - x0 >= Float(width) / 2, y1 - y0 >= Float(height) / 2 else { return full }
        // Whole pixels, even origin and size (keeps any chroma alignment simple for readers).
        let ix0 = Int(x0.rounded(.up) + 1) & ~1, iy0 = Int(y0.rounded(.up) + 1) & ~1
        let ix1 = Int(x1.rounded(.down)) - 1, iy1 = Int(y1.rounded(.down)) - 1
        let cw = max(2, (ix1 - ix0 + 1) & ~1), ch = max(2, (iy1 - iy0 + 1) & ~1)
        return (ix0, iy0, min(cw, width - ix0), min(ch, height - iy0))
    }
}
