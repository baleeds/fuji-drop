import CoreImage
import Foundation

/// The blur already in a photo (docs/BOKEH-PLAN.md, "The blur already there"): at each point the
/// σ of its defocus, measured from the picture's edges, for Lens Blur (`LensBlur`) to add to in
/// proportion. `tools/bokeh/smooth_sheet.py`'s `defocus`, which the plan's findings come from.
///
/// At edges a defocused picture's gradient is that of a step blurred by the lens: blurring it
/// again by σ₀ and comparing gradients gives the blur that was there, σ = σ₀ / √(R² − 1) with
/// R = |∇I| / |∇(I ∗ g_σ₀)| (Zhuo & Sim 2011). Read at the picture shrunk 1, 2, 4 and 8 times, each
/// reading kept where its blur is in the range that scale reads well, so a soft edge is read
/// where it's an edge at all; where strong crisp edges are dense at full size it's in focus,
/// whatever the coarser scales read (fine texture averages into soft-looking edges there).
/// Spread over the rest from ever wider rings of readings (flat areas have none), then along the
/// picture's edges (a guided filter), the subject's and the rest's apart.
///
/// Measured on the CPU at `longEdge` from the light sRGB-encoded (the masks' guide, which follows
/// no slider), once per decode (held, `HeldMaps`).
enum DefocusMap {
    /// The size it's measured at, and the unit of its σ: pixels of a picture this long.
    static let longEdge = 1500.0
    /// The most blur it reads, px; the map holds σ / this, 0…1.
    static let sigmaMax: Float = 24
    /// The re-blur, px.
    static let sigma0: Float = 1
    /// Each scale (shrunk `k` times) and the σ it keeps (in its own pixels), and the least gradient
    /// (luma per pixel) it trusts.
    static let scales: [(k: Int, lo: Float, hi: Float, floor: Float)] = [
        (1, 0, 2, 0.03), (2, 1, 2, 0.02), (4, 1, 2, 0.02), (8, 1, 3, 0.02),
    ]
    /// The blur the reading itself adds (σ², in the scale's own pixels): the central-difference
    /// gradient's, and at the shrunk scales the block average's too. Taken away in quadrature,
    /// or σ 3 px reads 4.3 (a step blurred by σ 0.5…16 px, Dec 18: 0.54…0.59 at full size,
    /// 0.67…0.78 shrunk, whatever the σ).
    static func readingBlur(k: Int) -> Float { k == 1 ? 0.56 : 0.73 }
    /// A full-size edge this strong (luma per pixel) and this sharp (σ as read, px, the reading's own
    /// blur not taken away) is in focus, and so is what's within `crispReach` px of many of them.
    static let crispGradient: Float = 0.04, crispSigma: Float = 1.2, crispReach: Float = 6
    /// Outside the subject an in-focus area narrower than twice this (px of the plane measured, as
    /// `crispReach`: at `longEdge` but for smaller photos) inside blur is read as blurred too: depth changes smoothly but at an object's edge, so thin sharp things
    /// inside blur (a garland's twigs, high-contrast and sharpened in camera) are misread, not in
    /// focus. A wall, the ground or a log in the focus plane is wider.
    static let sharpMinimum: Float = 12
    /// The weakest gradient that's an edge at all (Canny's low threshold in the prototype).
    static let edgeFloor: Float = 0.0098

    /// The map over `guide`'s extent: σ / `sigmaMax` (σ in pixels of a `longEdge` picture). `matte`
    /// (the Subject's, any size) keeps the subject's readings and the rest's apart and its edge
    /// unread (the step from a sharp subject to a soft background reads as sharp). Nil for an empty
    /// or infinite extent.
    static func image(guide: CIImage, matte: CIImage?) -> CIImage? {
        let e = guide.extent
        guard !e.isInfinite, e.width >= 16, e.height >= 16 else { return nil }
        let scale = min(1, longEdge / Double(max(e.width, e.height)))
        let w = max(Int((Double(e.width) * scale).rounded()), 16), h = max(Int((Double(e.height) * scale).rounded()), 16)
        var g = Plane(sampling: EditRenderer.grey(guide), width: w, height: h)
        for i in g.v.indices { g.v[i] = min(max(g.v[i], 0), 1) }
        let a = matte.map { Plane(sampling: $0, width: w, height: h) }
        // σ in pixels of a `longEdge` picture per measured pixel.
        let unit = Float(longEdge) / Float(max(w, h))
        var sigma = measure(g, matte: a)
        for i in sigma.v.indices { sigma.v[i] = min(max(sigma.v[i] * unit / sigmaMax, 0), 1) }
        let map = EditRenderer.lumaImage(sigma.v, width: w, height: h)
        return EditRenderer.enlarged(map, guide: guide).applyingFilter("CIColorClamp")
    }

    /// σ at each pixel of `g` (luma 0…1, sRGB-encoded), in its own pixels. `matte`: the subject,
    /// the same size.
    static func measure(_ g: Plane, matte a: Plane?) -> Plane {
        let (w, h) = (g.w, g.h)
        // The matte's edge, widened: not read. Partly covered pixels, or a step (a hard matte has
        // none partly covered, and the step from the subject to a dark background read as crisp).
        var matteEdge = Plane(width: w, height: h)
        if let a {
            let most = a.morphed(radius: 1, larger: true), least = a.morphed(radius: 1, larger: false)
            for i in a.v.indices where a.v[i] > 0.02 && a.v[i] < 0.98 || most.v[i] - least.v[i] > 0.5 { matteEdge.v[i] = 1 }
            matteEdge = matteEdge.maximum(radius: 4)
        }
        var num = Plane(width: w, height: h), conf = Plane(width: w, height: h), crisp = Plane(width: w, height: h)
        for s in scales {
            let gk = s.k == 1 ? g : g.shrunk(by: s.k)
            let ek = s.k == 1 ? matteEdge : matteEdge.shrunk(by: s.k)
            let (m0, gx, gy) = gk.gradient()
            let m1 = gk.gaussian(sigma0).gradient().magnitude
            let edge = Plane.edges(m0, gx, gy, floor: edgeFloor)
            var c = Plane(width: gk.w, height: gk.h), cs = Plane(width: gk.w, height: gk.h)
            for i in m0.v.indices where edge[i] && ek.v[i] < 0.01 && m0.v[i] > s.floor {
                let ratio = m0.v[i] / max(m1.v[i], 1e-6)
                guard ratio > 1 else { continue }
                let read = sigma0 / max(ratio * ratio - 1, 1e-6).squareRoot()
                // Strong, crisp edges at full size: defocus can't make them, so they're in focus.
                if s.k == 1, m0.v[i] > crispGradient, read < crispSigma { crisp.v[i] = 1 }
                let sk = max(read * read - readingBlur(k: s.k), 0).squareRoot()
                guard sk >= s.lo, sk <= s.hi else { continue }
                c.v[i] = m0.v[i]
                cs.v[i] = m0.v[i] * sk * Float(s.k)
            }
            conf.add(s.k == 1 ? c : c.resized(width: w, height: h))
            num.add(s.k == 1 ? cs : cs.resized(width: w, height: h))
        }
        var sigma = Plane(width: w, height: h)
        for i in sigma.v.indices where conf.v[i] > 1e-4 { sigma.v[i] = num.v[i] / conf.v[i] }

        // In focus where crisp edges are dense, whatever the coarser scales read (fine texture
        // averaged into soft-looking edges there).
        let density = crisp.shrunk(by: 2).gaussian(crispReach / 2).resized(width: w, height: h)
        let focus = density.map { Float(1 - smoothstep(Double($0), 0.01, 0.05)) }

        // Spread: the subject's readings over the subject, the rest's over the rest, each from near
        // to far (each pass where the one before had nothing in reach), the part's own mean where
        // even the widest has none.
        var out = Plane(width: w, height: h)
        let parts: [Plane] = a.map { subject in [subject.map { 1 - $0 }, subject] } ?? [Plane(width: w, height: h, repeating: 1)]
        for (index, part) in parts.enumerated() {
            let c = conf.times(part), sc = sigma.times(c)
            let total = c.sum
            guard total > 0 else { continue }
            let meanC = total / Float(c.v.count)
            var spread = Plane(width: w, height: h, repeating: sc.sum / total)
            // (radius px, worked on shrunk by, trust from…to of the readings' density)
            let passes: [(r: Float, f: Int, lo: Float, hi: Float)] = [(150, 8, 0.0005, 0.005), (40, 4, 0.02, 0.3), (8, 2, 0.02, 0.3)]
            for (r, f, lo, hi) in passes {
                let den = c.shrunk(by: f).gaussian(r / Float(f))
                var est = sc.shrunk(by: f).gaussian(r / Float(f))
                for i in est.v.indices { est.v[i] /= max(den.v[i], 1e-9) }
                let denFull = den.resized(width: w, height: h), estFull = est.resized(width: w, height: h)
                for i in spread.v.indices {
                    let trust = smoothstep(Double(denFull.v[i] / meanC), Double(lo), Double(hi))
                    spread.v[i] += (estFull.v[i] - spread.v[i]) * Float(trust)
                }
            }
            spread = spread.times(focus)
            // The rest (not the subject): sharp only in areas of some size, a closing (the largest
            // nearby, then the smallest of those).
            if index == 0 {
                let r = Int(sharpMinimum)
                spread = spread.morphed(radius: r, larger: true).morphed(radius: r, larger: false)
            }
            // Along the picture's edges, each part on its own: one across the matte's edge mixes
            // the background's blur into the subject's edge (beside a dark background its last
            // 12 px read σ 0.3…1.4, beside a light one 3…3.6).
            out.add(Plane.guided(g, spread, radius: 12, eps: 1e-3).times(part))
        }
        for i in out.v.indices { out.v[i] = min(max(out.v[i], 0), sigmaMax) }
        return out
    }
}

extension DefocusMap {
    /// A one-channel float picture in memory, rows top first: the defocus map's working plane.
    struct Plane {
        let w: Int, h: Int
        var v: [Float]

        init(width: Int, height: Int, repeating value: Float = 0) {
            (w, h) = (width, height)
            v = [Float](repeating: value, count: width * height)
        }

        init(width: Int, height: Int, values: [Float]) {
            (w, h, v) = (width, height, values)
        }

        /// `image`'s red channel scaled (Lanczos) to `width` × `height`.
        init(sampling image: CIImage, width: Int, height: Int) {
            let e = image.extent
            let sx = Double(width) / Double(e.width), sy = Double(height) / Double(e.height)
            let scaled = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)).clampedToExtent()
                .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: sx, kCIInputAspectRatioKey: sy / sx])
            let px = EditRenderer.rgbaFloats(scaled, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: nil)
            (w, h) = (width, height)
            v = (0..<(width * height)).map { px[$0 * 4] }
        }

        var sum: Float { v.reduce(0, +) }

        func map(_ f: (Float) -> Float) -> Plane { Plane(width: w, height: h, values: v.map(f)) }

        func times(_ o: Plane) -> Plane { Plane(width: w, height: h, values: zip(v, o.v).map { $0 * $1 }) }

        mutating func add(_ o: Plane) { for i in v.indices { v[i] += o.v[i] } }

        /// Each `k` × `k` block averaged (at least 8 × 8).
        func shrunk(by k: Int) -> Plane {
            let sw = max(w / k, 8), sh = max(h / k, 8)
            var out = Plane(width: sw, height: sh)
            let bw = max(w / sw, 1), bh = max(h / sh, 1)
            let n = Float(bw * bh)
            for y in 0..<sh {
                for x in 0..<sw {
                    var s: Float = 0
                    for yy in (y * bh)..<min((y + 1) * bh, h) {
                        let row = yy * w
                        for xx in (x * bw)..<min((x + 1) * bw, w) { s += v[row + xx] }
                    }
                    out.v[y * sw + x] = s / n
                }
            }
            return out
        }

        /// Scaled bilinearly to `width` × `height` (pixel centres aligned).
        func resized(width: Int, height: Int) -> Plane {
            var out = Plane(width: width, height: height)
            let sx = Float(w) / Float(width), sy = Float(h) / Float(height)
            for y in 0..<height {
                let fy = min(max((Float(y) + 0.5) * sy - 0.5, 0), Float(h - 1))
                let y0 = Int(fy), y1 = min(y0 + 1, h - 1), ty = fy - Float(y0)
                for x in 0..<width {
                    let fx = min(max((Float(x) + 0.5) * sx - 0.5, 0), Float(w - 1))
                    let x0 = Int(fx), x1 = min(x0 + 1, w - 1), tx = fx - Float(x0)
                    let top = v[y0 * w + x0] * (1 - tx) + v[y0 * w + x1] * tx
                    let bottom = v[y1 * w + x0] * (1 - tx) + v[y1 * w + x1] * tx
                    out.v[y * width + x] = top * (1 - ty) + bottom * ty
                }
            }
            return out
        }

        /// Gaussian blur of `sigma` px, the edges extended.
        func gaussian(_ sigma: Float) -> Plane {
            guard sigma > 0.01 else { return self }
            let r = Int((3 * sigma).rounded(.up))
            var k = (-r...r).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
            let total = k.reduce(0, +)
            for i in k.indices { k[i] /= total }
            var mid = Plane(width: w, height: h), out = Plane(width: w, height: h)
            for y in 0..<h {
                let row = y * w
                for x in 0..<w {
                    var s: Float = 0
                    for j in -r...r { s += v[row + min(max(x + j, 0), w - 1)] * k[j + r] }
                    mid.v[row + x] = s
                }
            }
            for y in 0..<h {
                for x in 0..<w {
                    var s: Float = 0
                    for j in -r...r { s += mid.v[min(max(y + j, 0), h - 1) * w + x] * k[j + r] }
                    out.v[y * w + x] = s
                }
            }
            return out
        }

        /// The largest value within `radius` px (a square), each pixel.
        func maximum(radius r: Int) -> Plane { morphed(radius: r, larger: true) }

        /// The largest (or smallest) value within `radius` px (a square), each pixel.
        func morphed(radius r: Int, larger: Bool) -> Plane {
            var mid = Plane(width: w, height: h), out = Plane(width: w, height: h)
            for y in 0..<h {
                for x in 0..<w {
                    var m = larger ? -Float.infinity : Float.infinity
                    for xx in max(x - r, 0)...min(x + r, w - 1) { m = larger ? max(m, v[y * w + xx]) : min(m, v[y * w + xx]) }
                    mid.v[y * w + x] = m
                }
            }
            for y in 0..<h {
                for x in 0..<w {
                    var m = larger ? -Float.infinity : Float.infinity
                    for yy in max(y - r, 0)...min(y + r, h - 1) { m = larger ? max(m, mid.v[yy * w + x]) : min(m, mid.v[yy * w + x]) }
                    out.v[y * w + x] = m
                }
            }
            return out
        }

        /// The gradient by central differences (one-sided at the edges): its magnitude and parts.
        func gradient() -> (magnitude: Plane, x: Plane, y: Plane) {
            var gx = Plane(width: w, height: h), gy = Plane(width: w, height: h), m = Plane(width: w, height: h)
            for y in 0..<h {
                for x in 0..<w {
                    let i = y * w + x
                    let l = v[y * w + max(x - 1, 0)], r = v[y * w + min(x + 1, w - 1)]
                    let u = v[max(y - 1, 0) * w + x], d = v[min(y + 1, h - 1) * w + x]
                    let dx = (r - l) / Float(min(x + 1, w - 1) - max(x - 1, 0))
                    let dy = (d - u) / Float(min(y + 1, h - 1) - max(y - 1, 0))
                    gx.v[i] = dx
                    gy.v[i] = dy
                    m.v[i] = (dx * dx + dy * dy).squareRoot()
                }
            }
            return (m, gx, gy)
        }

        /// Edge pixels: the gradient's magnitude a local maximum across the edge (along the gradient,
        /// in one of four directions) and over `floor`.
        static func edges(_ m: Plane, _ gx: Plane, _ gy: Plane, floor: Float) -> [Bool] {
            let (w, h) = (m.w, m.h)
            var out = [Bool](repeating: false, count: w * h)
            guard w > 2, h > 2 else { return out }
            for y in 1..<(h - 1) {
                for x in 1..<(w - 1) {
                    let i = y * w + x
                    let mag = m.v[i]
                    guard mag > floor else { continue }
                    // The gradient's direction, to the nearest 45°.
                    let angle = atan2(gy.v[i], gx.v[i])
                    var a = angle * 4 / .pi
                    if a < 0 { a += 4 }
                    let (dx, dy): (Int, Int)
                    switch Int(a.rounded()) % 4 {
                    case 0: (dx, dy) = (1, 0)
                    case 1: (dx, dy) = (1, 1)
                    case 2: (dx, dy) = (0, 1)
                    default: (dx, dy) = (-1, 1)
                    }
                    out[i] = mag >= m.v[(y + dy) * w + x + dx] && mag >= m.v[(y - dy) * w + x - dx]
                }
            }
            return out
        }

        /// The mean over a (2r + 1)² square, by an integral image; the square cut at the edges.
        func box(_ r: Int) -> Plane {
            var integral = [Double](repeating: 0, count: (w + 1) * (h + 1))
            for y in 0..<h {
                var row: Double = 0
                for x in 0..<w {
                    row += Double(v[y * w + x])
                    integral[(y + 1) * (w + 1) + x + 1] = integral[y * (w + 1) + x + 1] + row
                }
            }
            var out = Plane(width: w, height: h)
            for y in 0..<h {
                let y0 = max(y - r, 0), y1 = min(y + r + 1, h)
                for x in 0..<w {
                    let x0 = max(x - r, 0), x1 = min(x + r + 1, w)
                    let s = integral[y1 * (w + 1) + x1] - integral[y0 * (w + 1) + x1]
                        - integral[y1 * (w + 1) + x0] + integral[y0 * (w + 1) + x0]
                    out.v[y * w + x] = Float(s / Double((y1 - y0) * (x1 - x0)))
                }
            }
            return out
        }

        /// He's guided filter: `p` smoothed along `guide`'s edges.
        static func guided(_ guide: Plane, _ p: Plane, radius r: Int, eps: Float) -> Plane {
            let mi = guide.box(r), mp = p.box(r)
            let mii = guide.times(guide).box(r), mip = guide.times(p).box(r)
            var a = Plane(width: p.w, height: p.h), b = Plane(width: p.w, height: p.h)
            for i in a.v.indices {
                a.v[i] = (mip.v[i] - mi.v[i] * mp.v[i]) / (mii.v[i] - mi.v[i] * mi.v[i] + eps)
                b.v[i] = mp.v[i] - a.v[i] * mi.v[i]
            }
            let ma = a.box(r), mb = b.box(r)
            var out = Plane(width: p.w, height: p.h)
            for i in out.v.indices { out.v[i] = ma.v[i] * guide.v[i] + mb.v[i] }
            return out
        }
    }
}
