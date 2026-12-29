import Foundation
import simd

/// Where a reference pixel lies in a frame: the frame's homography (`HDRMerger.align`) after a
/// smooth field of per-tile shifts (`TileAlignment`) that follows what one homography can't (a
/// child moving between frames, parallax). Reference (x, y) → frame `homography` · (x + d, y + d').
struct FrameWarp: Sendable {
    let homography: simd_float3x3
    let flow: FlowGrid?

    @inline(__always)
    func map(_ x: Float, _ y: Float) -> SIMD2<Float> {
        var x = x, y = y
        if let flow {
            let d = flow.value(x, y)
            x += d.x; y += d.y
        }
        let p = homography * SIMD3<Float>(x, y, 1)
        return SIMD2(p.x / p.z, p.y / p.z)
    }
}

/// Shifts (full-resolution pixels) at nodes every `spacing` pixels from (0, 0), read bilinearly.
struct FlowGrid: Sendable {
    let spacing: Int
    let gw: Int, gh: Int
    var d: [SIMD2<Float>]

    init(spacing: Int, width: Int, height: Int) {
        self.spacing = spacing
        gw = (width - 1) / spacing + 2
        gh = (height - 1) / spacing + 2
        d = [SIMD2<Float>](repeating: .zero, count: gw * gh)
    }

    @inline(__always)
    func value(_ x: Float, _ y: Float) -> SIMD2<Float> {
        let s = Float(spacing)
        let gx = min(max(x / s, 0), Float(gw - 1)), gy = min(max(y / s, 0), Float(gh - 1))
        let x0 = min(Int(gx), gw - 2), y0 = min(Int(gy), gh - 2)
        let fx = gx - Float(x0), fy = gy - Float(y0)
        let i = y0 * gw + x0
        let top = d[i] * (1 - fx) + d[i + 1] * fx
        let bottom = d[i + gw] * (1 - fx) + d[i + gw + 1] * fx
        return top * (1 - fy) + bottom * fy
    }

    /// Median length and 90th percentile of the shifts, for the log.
    var spread: (median: Float, p90: Float) {
        let m = d.map { simd_length($0) }.sorted()
        guard !m.isEmpty else { return (0, 0) }
        return (m[m.count / 2], m[m.count * 9 / 10])
    }
}

/// Per-tile alignment after the homography, coarse to fine as in Google's HDR+ (Hasinoff et
/// al. 2016): on square-root luminance (`encode`: noise about even from shadows to highlights), each
/// frame already warped by its homography is matched to the reference tile by tile:
/// - quarter size: 16 px tiles (64 at full size) every 32 full-size px, searched ±6 (±24 full);
/// - half size: 16 px tiles (32 full) every 16 px, ±2 around the coarser shift;
/// - full size: 32 px tiles every 16 px, ±1, then a parabola through the sums for a sub-pixel
///   shift.
/// Each level also tries no shift at all (the homography's own answer). Tiles too flat to
/// match against the noise keep the coarser level's shift, and a 3×3 median clears outliers.
/// Where a tile still doesn't match (a hand that moved and turned), the merge's agreement test
/// leaves that frame out there.
enum TileAlignment {
    /// Node spacing of the final field (full-size pixels).
    static let spacing = 16

    /// A frame's luminance at three sizes (full, half, quarter), square-rooted.
    struct Pyramid {
        let levels: [Level]
    }

    struct Level {
        let w: Int, h: Int
        /// Full-size pixels per pixel here.
        let factor: Int
        let px: [Float]
    }

    /// Luminance (0…65535) for matching: clamped at `limit`, then the square root of it plus the
    /// level where read noise equals shot noise (`FrameMerger.noiseFloor`), so noise is about
    /// even everywhere, the shadows too (a plain square root swells their read noise).
    @inline(__always)
    static func encode(_ l: Float, _ limit: Float) -> Float {
        (min(max(l, 0), limit) + FrameMerger.noiseFloor * 65535).squareRoot()
    }

    /// The reference's pyramid: its luminance, clamped at `limit`.
    static func pyramid(_ f: XTransImage, limit: Float) -> Pyramid {
        let w = f.width, h = f.height
        var full = [Float](repeating: 0, count: w * h)
        full.withUnsafeMutableBufferPointer { out in
            f.pixels.withUnsafeBufferPointer { px in
                let out = SendableBox(out)
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    for x in 0..<w {
                        let i = (y * w + x) * 3
                        let l = HDRMerger.lum(Float(px[i]), Float(px[i + 1]), Float(px[i + 2]))
                        out.value[y * w + x] = encode(l, limit)
                    }
                }
            }
        }
        return build(full, w, h)
    }

    /// A frame's pyramid in the reference's geometry, through `homography`, normalized by
    /// `gain` and clamped at `limit`. Pixels outside the frame are NaN.
    static func pyramid(_ f: XTransImage, homography: simd_float3x3, gain: Float, limit: Float) -> Pyramid {
        let w = f.width, h = f.height
        var full = [Float](repeating: .nan, count: w * h)
        let warp = FrameWarp(homography: homography, flow: nil)
        full.withUnsafeMutableBufferPointer { out in
            f.pixels.withUnsafeBufferPointer { px in
                let out = SendableBox(out)
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    for x in 0..<w {
                        guard let s = HDRMerger.sample(px, w, h, warp, x, y) else { continue }
                        out.value[y * w + x] = encode(HDRMerger.lum(s.x, s.y, s.z) / gain, limit)
                    }
                }
            }
        }
        return build(full, w, h)
    }

    private static func build(_ full: [Float], _ w: Int, _ h: Int) -> Pyramid {
        var levels = [Level(w: w, h: h, factor: 1, px: full)]
        for _ in 0..<2 {
            let a = levels.last!
            let nw = a.w / 2, nh = a.h / 2
            var out = [Float](repeating: 0, count: nw * nh)
            for y in 0..<nh {
                for x in 0..<nw {
                    let i = 2 * y * a.w + 2 * x
                    out[y * nw + x] = (a.px[i] + a.px[i + 1] + a.px[i + a.w] + a.px[i + a.w + 1]) / 4 // NaN spreads
                }
            }
            levels.append(Level(w: nw, h: nh, factor: a.factor * 2, px: out))
        }
        return Pyramid(levels: levels)
    }

    /// The noise of a full-size level (robust spread of a 4-neighbour Laplacian over √20): each
    /// coarser level has half of it.
    static func noise(_ l: Level) -> Float {
        var v: [Float] = []
        v.reserveCapacity((l.w / 7) * (l.h / 7))
        for y in stride(from: 1, to: l.h - 1, by: 7) {
            for x in stride(from: 1, to: l.w - 1, by: 7) {
                let i = y * l.w + x
                let d = 4 * l.px[i] - l.px[i - 1] - l.px[i + 1] - l.px[i - l.w] - l.px[i + l.w]
                if d.isFinite { v.append(abs(d)) }
            }
        }
        guard !v.isEmpty else { return 1 }
        v.sort()
        return v[v.count / 2] * 1.4826 / Float(20).squareRoot()
    }

    /// The shift field taking `reference` onto `frame` (both from `pyramid`).
    static func flow(reference: Pyramid, frame: Pyramid, noise: Float) -> FlowGrid {
        let full = reference.levels[0]
        let coarse = estimate(reference.levels[2], frame.levels[2], spacing: 32, tile: 16, radius: 6, guess: nil,
                              noise: noise / 4, subpixel: false, width: full.w, height: full.h)
        let middle = estimate(reference.levels[1], frame.levels[1], spacing: 16, tile: 16, radius: 2, guess: coarse,
                              noise: noise / 2, subpixel: false, width: full.w, height: full.h)
        let fine = estimate(full, frame.levels[0], spacing: spacing, tile: 32, radius: 1, guess: middle,
                            noise: noise, subpixel: true, width: full.w, height: full.h)
        return median(fine)
    }

    /// One level: for each node, the shift (full-size px) whose tile best matches, searched
    /// within `radius` (this level's px) of the guess (from the coarser field) and of no shift.
    private static func estimate(_ ref: Level, _ img: Level, spacing: Int, tile: Int, radius: Int, guess: FlowGrid?,
                                 noise: Float, subpixel: Bool, width: Int, height: Int) -> FlowGrid {
        precondition(tile % 8 == 0, "tiles are summed 8 lanes at a time")
        var grid = FlowGrid(spacing: spacing, width: width, height: height)
        let f = Float(ref.factor), w = ref.w, h = ref.h, gw = grid.gw
        // A tile with less spread than this is mostly noise: it keeps the guess.
        let minVariance = 4 * noise * noise
        grid.d.withUnsafeMutableBufferPointer { out in
            ref.px.withUnsafeBufferPointer { rp in
                img.px.withUnsafeBufferPointer { ip in
                    let out = SendableBox(out), refBox = SendableBox(rp), imgBox = SendableBox(ip)
                    DispatchQueue.concurrentPerform(iterations: grid.gh) { j in
                        let rp = refBox.value, ip = imgBox.value
                        for i in 0..<gw {
                            let nx = Float(i * spacing), ny = Float(j * spacing)
                            let g = guess?.value(nx, ny) ?? .zero
                            out.value[j * gw + i] = g
                            // The tile around the node, inside this level.
                            let x0 = min(max(Int(nx / f) - tile / 2, 0), w - tile)
                            let y0 = min(max(Int(ny / f) - tile / 2, 0), h - tile)
                            guard x0 >= 0, y0 >= 0 else { continue }
                            var sum: Float = 0, sq: Float = 0
                            for y in y0..<y0 + tile {
                                for x in x0..<x0 + tile { let v = rp[y * w + x]; sum += v; sq += v * v }
                            }
                            let n = Float(tile * tile), mean = sum / n
                            guard sq / n - mean * mean > minVariance else { continue }
                            func cost(_ dx: Int, _ dy: Int) -> Float {
                                guard x0 + dx >= 0, y0 + dy >= 0, x0 + dx + tile <= w, y0 + dy + tile <= h else { return .infinity }
                                // 8 lanes at a time (tiles are 16 or 32 wide): a scalar float sum
                                // can't be vectorized by the compiler.
                                var acc = SIMD8<Float>.zero
                                let rb = UnsafeRawPointer(rp.baseAddress!), ib = UnsafeRawPointer(ip.baseAddress!)
                                let stride = MemoryLayout<Float>.stride
                                for y in y0..<y0 + tile {
                                    let r = y * w + x0, o = (y + dy) * w + x0 + dx
                                    for x in Swift.stride(from: 0, to: tile, by: 8) {
                                        let d = rb.loadUnaligned(fromByteOffset: (r + x) * stride, as: SIMD8<Float>.self)
                                            - ib.loadUnaligned(fromByteOffset: (o + x) * stride, as: SIMD8<Float>.self)
                                        acc += d * d
                                    }
                                }
                                let s = acc.sum()
                                return s.isNaN ? .infinity : s
                            }
                            let gx = Int((g.x / f).rounded()), gy = Int((g.y / f).rounded())
                            var best = (dx: 0, dy: 0, c: cost(0, 0))
                            var centres = [(gx, gy)]
                            if max(abs(gx), abs(gy)) > radius { centres.append((0, 0)) }
                            for (cx, cy) in centres {
                                for dy in cy - radius...cy + radius {
                                    for dx in cx - radius...cx + radius {
                                        let c = cost(dx, dy)
                                        if c < best.c { best = (dx, dy, c) }
                                    }
                                }
                            }
                            guard best.c.isFinite else { continue }
                            var sx = Float(best.dx), sy = Float(best.dy)
                            if subpixel {
                                func vertex(_ a: Float, _ b: Float, _ c: Float) -> Float {
                                    let k = a - 2 * b + c
                                    return k > 0 && a.isFinite && c.isFinite ? min(max(0.5 * (a - c) / k, -0.5), 0.5) : 0
                                }
                                sx += vertex(cost(best.dx - 1, best.dy), best.c, cost(best.dx + 1, best.dy))
                                sy += vertex(cost(best.dx, best.dy - 1), best.c, cost(best.dx, best.dy + 1))
                            }
                            out.value[j * gw + i] = SIMD2(sx, sy) * f
                        }
                    }
                }
            }
        }
        return grid
    }

    /// 3×3 median of each component.
    private static func median(_ g: FlowGrid) -> FlowGrid {
        var out = g
        var xs = [Float](), ys = [Float]()
        xs.reserveCapacity(9); ys.reserveCapacity(9)
        for j in 0..<g.gh {
            for i in 0..<g.gw {
                xs.removeAll(keepingCapacity: true); ys.removeAll(keepingCapacity: true)
                for dj in -1...1 {
                    for di in -1...1 {
                        let a = i + di, b = j + dj
                        guard a >= 0, b >= 0, a < g.gw, b < g.gh else { continue }
                        xs.append(g.d[b * g.gw + a].x); ys.append(g.d[b * g.gw + a].y)
                    }
                }
                xs.sort(); ys.sort()
                out.d[j * g.gw + i] = SIMD2(xs[xs.count / 2], ys[ys.count / 2])
            }
        }
        return out
    }
}
