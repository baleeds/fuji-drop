import CoreImage
import Foundation

/// Smart Contrast (Dec 21, `docs/AUTO-PLAN.md`, Exposure; "area tone" while prototyped): areas
/// of the frame moved as wholes, as the iPhone's pictures and the owner's edits do and Shadows can't (its local part
/// reads 2 % of the long edge, its knee 2 stops under mid-grey, so it flattens what it lifts).
///
/// The light's areas come from a bilateral grid: `tiles` across the long edge × `bins` of
/// brightness, each cell its pixels' mean log luminance (stops from the stock's mid-grey), the
/// grid smoothed a little. Each cell gets a gain, and each pixel takes its gain from its own
/// tile and its own brightness, blended between cells: a dark object beside a bright wall in
/// one tile gets its own gain, and the pixels of one area share theirs, so its detail stays
/// (on the still life the iPhone's grid of 8 × 4 explained 66 % of what one curve left at
/// object scale, a plain map of 8 tiles 35 %; `tools/gain-grid.py`).
///
/// It does the regional share of Shadows and Highlights on new edits (`EditSettings.areaTone`;
/// `grid`). Deepening (Shadows negative; Smart Contrast's Darks while prototyped): areas more
/// than `knee` stops under the frame's middle area (the area map's median) go down by a slope a
/// stop past it (a soft knee), the gain at most `floor`. Auto picks it per photo (`autoDarks`) so its dark
/// areas (the area map's 5th percentile) reach `targetDepth` stops under the middle, 0 for
/// frames already that deep. Depth is judged as the picture shows it: the
/// area levels through the stock's curve as the renderer calls it (`FilmStock.render`, with
/// the edit's black offset, Intensity's blend with Standard and Contrast: `Picture`), whose toe
/// and black offset pull dark areas further apart than the light (judged in light, frames 4–5
/// stops deep in the picture went 2 stops deeper still; without the black offset, 1–1.7). The iPhone's dark areas sit 4.0 stops under its
/// middle (shade 4.1, sun 3.9, indoor 4.5), the owner's 4.0–4.9, Auto's 2.75–3.0 (indoor 4.2)
/// (`tools/area-stats.py`). A fixed slope (Dec 21, the first try) left shade short and took
/// indoor past both.
///
/// Darks is held back on the Subject and people by `holdShare` (owner, Dec 21: dark clothes and
/// hair lost their detail at full; outside them the contrast came back as wanted).
///
/// The grid is measured from the analysis' decode (`EditAnalysis.areaLevels`), the edit's
/// exposure laid on (`shift`), so a slider or a zoomed render doesn't measure again; without an
/// analysis, from the light itself.
enum AreaTone {
    static let tiles = 8, bins = 4
    /// The brightness bins' span, stops from mid-grey.
    static let lo = -7.0, hi = 2.5
    /// The size the grid is measured at (long edge).
    static let measureLongEdge = 256.0
    /// Deepening's share held back on the Subject and people.
    static let holdShare = 0.4
    /// `targetDepth`: 3.4 as the stage reads its 256 px light, which lands the finished pictures'
    /// area spread at the iPhone's and the owner's (all 5.27; at 4.0, 5.61 and indoor past both:
    /// the stage reads depth 0.4–1.1 stops shallower than the picture shows).
    static let targetDepth = 3.4, knee = 1.0, softness = 0.5, maxSlope = 0.75, floor = -2.0
    /// Deepening at full (Shadows −1 on the areas): twice the most Auto solves for (owner, Dec 21: at `maxSlope` the slider topped
    /// out too soon), so Auto's Darks is at most ½.
    static let darksSlope = 1.5
    /// Shadows' area lift at full: per stop past the knee (under 1: areas keep their order), at
    /// most `liftCap` stops. Highlights' raise at full: per stop past a stop over the middle, to at
    /// most `raiseHeadroom` stops under white (Lights' Auto headroom). Starting values (Dec 21).
    static let liftSlope = 0.75, liftCap = 2.5, raiseSlope = 0.5, raiseHeadroom = 0.35
    /// Bringing under white (Highlights negative; Lights while prototyped, Dec 21), in the dark
    /// side's zones: areas more than `knee`
    /// over the middle area that the picture shows less than its headroom under white (their
    /// level through the stock's curve) taken down as wholes until they sit there (a soft
    /// ceiling, `softness`), at most `brightFloor` and never under `knee` over the middle, so their
    /// detail comes out of the stock's shoulder and the frame as a whole (a bright scene,
    /// Exposure's) stays. Pictures with over 2 % of the frame at white: iPhone 1 of 46, Auto 13
    /// of 69 (about 8 with bright areas far over the middle, 5 bright throughout), the owner's 7
    /// of 33 (`docs/AUTO-PLAN.md`, Exposure).
    /// The slider sets the headroom: its strength × `lightsHeadroom` stops under white (owner,
    /// Dec 21: a fixed 0.35 was too weak), the pull eased in over the first `lightsRamp`. (As
    /// Auto tried it, 0.35 stop: headroom 0.6 took bright areas to 1.17 over the middle, under
    /// the iPhone's 1.25; 0.35, 1.24.)
    static let lightsHeadroom = 1.0, lightsRamp = 0.2, brightFloor = -1.5

    /// Linear luminance at about `measureLongEdge`, rows top first: what the grid is measured from.
    struct Levels: Sendable {
        let width: Int, height: Int
        let luma: [Float]

        /// Halves `luma` (`width` × `height`, rows top first) until it's at most `measureLongEdge`.
        init(luma: [Float], width: Int, height: Int) {
            var (l, w, h) = (luma, width, height)
            while Double(max(w, h)) > AreaTone.measureLongEdge * 1.5, w >= 2, h >= 2 {
                let (hw, hh) = (w / 2, h / 2)
                var out = [Float](repeating: 0, count: hw * hh)
                for y in 0..<hh {
                    for x in 0..<hw {
                        let i = 2 * y * w + 2 * x
                        out[y * hw + x] = (l[i] + l[i + 1] + l[i + w] + l[i + w + 1]) / 4
                    }
                }
                (l, w, h) = (out, hw, hh)
            }
            (self.luma, self.width, self.height) = (l, w, h)
        }

        /// `light`'s (linear, any working space), read back at `measureLongEdge`.
        init(_ light: CIImage) {
            let e = light.extent
            let k = min(1, AreaTone.measureLongEdge / max(e.width, e.height))
            let small = light.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
            let se = small.extent.integral
            let px = EditRenderer.rgbaFloats(small, bounds: se, colorSpace: EditRenderer.linearSRGB)
            let n = Int(se.width) * Int(se.height)
            (luma, width, height) = ((0..<n).map { i in Float(SRGB.luma(Double(px[i * 4]), Double(px[i * 4 + 1]), Double(px[i * 4 + 2]))) },
                                     Int(se.width), Int(se.height))
        }
    }

    /// Gains in stops, one plane per bin for each side, each `ty` rows (top first) of `tx`.
    struct Grid {
        let tx: Int, ty: Int
        var darkGains: [[Float]], lightGains: [[Float]]
        /// Each cell's area level, stops from mid-grey (`shift` laid on), one plane per bin.
        var areas: [[Float]]
        /// The frame's middle area and its dark areas (the area map's median and 5th
        /// percentile), stops from mid-grey, and the slope solved for them.
        var pivot: Double, darks: Double, slope: Double
        /// Its bright areas (the area map's 95th percentile), stops from mid-grey.
        var brights = 0.0
    }

    /// The grid of `light` (linear, any working space) and each cell's gain for `darks`.
    /// How the renderer calls the stock (`EditRenderer.filmFinish`).
    struct Picture {
        var stock: FilmStock
        var standard: FilmStock? = nil
        /// Intensity (Standard's share is 1 − it), the edit's total exposure, Contrast.
        var amount = 1.0, exposure: Double? = nil, contrast = 0.0
        var tone = FilmTone()
    }

    /// The stock's curve: output stops (luma of its picture, from 0.18) for light `stops` from
    /// its mid-grey, tabulated over `lo…hi` (a grey's).
    static func outputCurve(_ p: Picture) -> (Double) -> Double {
        let mid = p.stock.header.input.middleGrey
        let n = 96
        let xs = (0..<n).map { lo - 2 + Double($0) * (hi - lo + 4) / Double(n - 1) }
        let k = Float(min(max(p.amount, 0), 1))
        let ys = xs.map { s -> Double in
            let v = SIMD3<Float>(repeating: Float(mid * pow(2, s)))
            var c = p.stock.render(linear: v, exposure: p.exposure, contrast: p.contrast, tone: p.tone)
            if let standard = p.standard, standard.id != p.stock.id, k < 0.999 {
                c = standard.render(linear: v, exposure: p.exposure, contrast: p.contrast, tone: p.tone) * (1 - k) + c * k
            }
            func lin(_ e: Float) -> Double { let e = Double(e); return e <= 0.04045 ? e / 12.92 : pow((e + 0.055) / 1.055, 2.4) }
            return log2(max(SRGB.luma(lin(c.x), lin(c.y), lin(c.z)), 1.0 / 4096) / 0.18)
        }
        return { s in
            let f = min(max((s - xs[0]) / (xs[n - 1] - xs[0]), 0), 1) * Double(n - 1)
            let i = min(Int(f), n - 2)
            return ys[i] + (ys[i + 1] - ys[i]) * (f - Double(i))
        }
    }

    /// Darks' value that takes this photo's dark areas to `targetDepth` (Auto's), 0 where they're
    /// already as deep: the solved slope (at most `maxSlope`) over `darksSlope`.
    static func autoDarks(_ levels: Levels, shift: Double = 0, picture: Picture) -> Double {
        grid(levels, shift: shift, picture: picture, shadows: 0, solving: true).slope / darksSlope
    }

    /// The grid of `levels` with `shift` stops laid on, and each cell's gain for Shadows' and
    /// Highlights' area parts (−1…1 each, the slider times its area share).
    /// - Shadows negative deepens dark areas (Smart Contrast's Darks, Dec 21): a strength, the
    ///   slope −`shadows` × `darksSlope`, the same on every photo (as "how much of the way to the
    ///   target" it did nothing on photos already that deep, 15 of 69 samples); Auto's from
    ///   `autoDarks`. Positive lifts them as wholes by `shadows` × `liftSlope` (under 1, so a
    ///   darker area stays darker).
    /// - Highlights negative brings bright areas under white (Lights: −`highlights` ×
    ///   `lightsHeadroom` stops under it). Positive raises areas over a stop above the middle by
    ///   `highlights` × `raiseSlope` per stop past it, never past `raiseHeadroom` under white.
    /// `solving`: the deepening slope to the target depth instead.
    static func grid(_ levels: Levels, shift: Double = 0, picture: Picture, shadows: Double, highlights: Double = 0,
                     solving: Bool = false) -> Grid {
        let middleGrey = picture.stock.header.input.middleGrey
        let (w, h) = (levels.width, levels.height)
        let px = levels.luma
        let offset = shift - log2(middleGrey)
        let tx = w >= h ? tiles : max(1, Int((Double(tiles) * Double(w) / Double(h)).rounded()))
        let ty = w >= h ? max(1, Int((Double(tiles) * Double(h) / Double(w)).rounded())) : tiles
        var sum = [Double](repeating: 0, count: tx * ty * bins), count = sum
        var cells = [Int](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let l = log2(max(Double(px[i]), 1e-6)) + offset
                let cx = min(tx - 1, max(0, Int(((Double(x) + 0.5) / Double(w) * Double(tx) - 0.5).rounded())))
                let cy = min(ty - 1, max(0, Int(((Double(y) + 0.5) / Double(h) * Double(ty) - 0.5).rounded())))
                let cz = min(bins - 1, max(0, Int((min(max((l - lo) / (hi - lo), 0), 1) * Double(bins) - 0.5).rounded())))
                let c = (cz * ty + cy) * tx + cx
                cells[i] = c
                sum[c] += l
                count[c] += 1
            }
        }
        // Smoothed across tiles (1-2-1 each way) and bins (1-4-1), sums and counts alike.
        func smoothed(_ v: [Double]) -> [Double] {
            var out = v
            for axis in 0..<3 {
                let src = out
                for z in 0..<bins {
                    for y in 0..<ty {
                        for x in 0..<tx {
                            func at(_ dz: Int, _ dy: Int, _ dx: Int) -> Double {
                                let zz = min(max(z + dz, 0), bins - 1), yy = min(max(y + dy, 0), ty - 1), xx = min(max(x + dx, 0), tx - 1)
                                return src[(zz * ty + yy) * tx + xx]
                            }
                            let c = (z * ty + y) * tx + x
                            switch axis {
                            case 0: out[c] = (at(0, 0, -1) + 2 * at(0, 0, 0) + at(0, 0, 1)) / 4
                            case 1: out[c] = (at(0, -1, 0) + 2 * at(0, 0, 0) + at(0, 1, 0)) / 4
                            default: out[c] = (at(-1, 0, 0) + 4 * at(0, 0, 0) + at(1, 0, 0)) / 6
                            }
                        }
                    }
                }
            }
            return out
        }
        let s = smoothed(sum), n = smoothed(count)
        // Each cell's area level (a cell nobody falls in takes its bin's own middle), and each
        // pixel's: the area map, as `tools/area-stats.py` measures it (nearest cell).
        let areas = (0..<(tx * ty * bins)).map { i in
            n[i] > 1e-6 ? s[i] / n[i] : lo + (Double(i / (tx * ty)) + 0.5) * (hi - lo) / Double(bins)
        }
        let map = cells.map { areas[$0] }.sorted()
        let pivot = map.isEmpty ? 0 : map[map.count / 2], dark = map.isEmpty ? 0 : map[map.count / 20]
        let bright = map.isEmpty ? 0 : map[map.count * 19 / 20]
        func softplus(_ v: Double) -> Double { softness * log(1 + exp(v / softness)) }
        // The slope that takes the dark areas to the target depth in the picture (bisection:
        // the depth grows with the slope) when solving; else Darks' own.
        let out = outputCurve(picture)
        func depth(_ slope: Double) -> Double {
            out(pivot) - out(dark + max(-slope * softplus((pivot - knee) - dark), floor))
        }
        var slope = 0.0
        if solving, depth(0) < targetDepth {
            if depth(maxSlope) <= targetDepth { slope = maxSlope } else {
                var (a, b) = (0.0, maxSlope)
                for _ in 0..<24 { let m = (a + b) / 2; if depth(m) < targetDepth { a = m } else { b = m } }
                slope = (a + b) / 2
            }
        }
        if !solving { slope = min(max(-shadows, 0), 1) * darksSlope }
        let lift = min(max(shadows, 0), 1) * liftSlope
        let lights = max(-highlights, 0), raise = min(max(highlights, 0), 1) * raiseSlope
        // The bright side: each cell's light level whose picture sits `headroom` under white (a
        // soft ceiling), by bisection (the curve rises with the light).
        let white = log2(1 / 0.18) - min(max(lights, 0), 1) * lightsHeadroom
        func level(showing target: Double) -> Double {
            var (a, b) = (lo - 2, hi + 2)
            for _ in 0..<24 { let m = (a + b) / 2; if out(m) < target { a = m } else { b = m } }
            return (a + b) / 2
        }
        let ceiling = lights > 0.001 ? level(showing: white) : .infinity
        let share = min(max(lights, 0) / lightsRamp, 1)
        let top = raise > 0.001 ? level(showing: log2(1 / 0.18) - raiseHeadroom) : .infinity
        var darkGains = [[Float]](repeating: [Float](repeating: 0, count: tx * ty), count: bins), lightGains = darkGains
        for z in 0..<bins {
            for c in 0..<(tx * ty) {
                let a = areas[z * tx * ty + c]
                darkGains[z][c] = Float(max(-slope * softplus((pivot - knee) - a), floor) + min(lift * softplus((pivot - knee) - a), liftCap))
                if ceiling.isFinite {
                    lightGains[z][c] = Float(share * max(-softplus(a - ceiling), brightFloor, -max(a - (pivot + knee), 0)))
                }
                if top.isFinite {
                    lightGains[z][c] += Float(max(min(raise * max(a - (pivot + knee), 0), top - a), 0))
                }
            }
        }
        let planes = (0..<bins).map { z in (0..<(tx * ty)).map { Float(areas[z * tx * ty + $0]) } }
        return Grid(tx: tx, ty: ty, darkGains: darkGains, lightGains: lightGains, areas: planes, pivot: pivot, darks: dark, slope: slope,
                    brights: bright)
    }

    /// `levels`: the analysis' (`EditAnalysis.areaLevels`), `shift` stops under `light`; nil
    /// measures `light`. `guide`: the analysis' base layer (`EditAnalysis.base`, laid over the
    /// picture), its luminance `shift` stops under `light`'s too: each pixel picks its bin by its
    /// area's brightness, edge-aware, not its own, so an area's texture all takes one gain (by its
    /// own, stripes a stop apart between two bins kept 75 % of their contrast). Nil: its own.
    /// `hold`: the Subject and people, where deepening is held back by `holdShare`. `black`: the
    /// photo's protected black (stops from the stock's mid-grey, `FilmLight`'s): the lift fades
    /// out toward it by each pixel's own light, so the darkest stay put.
    static func apply(_ light: CIImage, shadows: Double, highlights: Double = 0, picture: Picture, levels: Levels? = nil,
                      guide: CIImage? = nil, shift: Double = 0, hold: CIImage? = nil, holdShare: Double = AreaTone.holdShare,
                      black: Double = FilmTuning.blackCap) -> CIImage {
        let middleGrey = picture.stock.header.input.middleGrey
        guard abs(shadows) > 0.001 || abs(highlights) > 0.001, let kernel else { return light }
        let e = light.extent
        guard !e.isInfinite, e.width > 1, e.height > 1,
              let linear = light.matchedFromWorkingSpace(to: EditRenderer.linearSRGB) else { return light }
        let g = levels.map { grid($0, shift: shift, picture: picture, shadows: shadows, highlights: highlights) }
            ?? grid(Levels(light), picture: picture, shadows: shadows, highlights: highlights)
        func planes(_ gains: [[Float]]) -> [CIImage] { gains.map { laid(EditRenderer.lumaImage($0, width: g.tx, height: g.ty), g, over: e) } }
        let held = hold.map { $0.clampedToExtent().cropped(to: e) } ?? CIImage(color: .black).cropped(to: e)
        let args: [Any] = [linear, guide ?? linear, held] + planes(g.darkGains) + planes(g.lightGains)
            + [Float(lo), Float(hi), Float(middleGrey), Float(bins), Float(guide == nil ? 0 : 1), Float(shift),
               Float(hold == nil ? 0 : min(max(holdShare, 0), 1)), Float(black), Float(FilmTuning.blackWidth)]
        guard let out = kernel.apply(extent: e, arguments: args) else { return light }
        return out.matchedToWorkingSpace(from: EditRenderer.linearSRGB)?.cropped(to: e) ?? light
    }

    /// A grid's plane (`tx` × `ty`) laid over `e`: cell centres on tile centres, bilinear between.
    static func laid(_ plane: CIImage, _ g: Grid, over e: CGRect) -> CIImage {
        plane.clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: e.width / CGFloat(g.tx), y: e.height / CGFloat(g.ty)))
            .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY)).cropped(to: e)
    }

    // MARK: Show Tone Map

    /// Show Tone Map's Areas: each pixel at its area's brightness as the picture will show it
    /// (the area's level, its gain for `shadows` and `highlights` on, through the stock's curve),
    /// the dark zone (more than `knee` under the middle area: where deepening and lifting act)
    /// tinted blue, the bright zone (more than `knee` over it) orange. Opaque. Arguments as `apply`'s.
    static func areaMap(_ light: CIImage, shadows: Double, highlights: Double, picture: Picture, levels: Levels? = nil,
                        guide: CIImage? = nil, shift: Double = 0) -> CIImage? {
        let middleGrey = picture.stock.header.input.middleGrey
        let e = light.extent
        guard let kernel = kernels["areaMap"], !e.isInfinite, e.width > 1, e.height > 1,
              let linear = light.matchedFromWorkingSpace(to: EditRenderer.linearSRGB) else { return nil }
        let g = levels.map { grid($0, shift: shift, picture: picture, shadows: shadows, highlights: highlights) }
            ?? grid(Levels(light), picture: picture, shadows: shadows, highlights: highlights)
        let out = outputCurve(picture)
        // Per bin: shown luminance, dark zone, bright zone (a stop's ramp across each edge).
        let cells = (0..<bins).map { z -> CIImage in
            var px = [Float](repeating: 1, count: g.tx * g.ty * 4)
            for c in 0..<(g.tx * g.ty) {
                let a = Double(g.areas[z][c])
                let shown = 0.18 * pow(2, out(a + Double(g.darkGains[z][c] + g.lightGains[z][c])))
                px[c * 4] = Float(min(shown, 1))
                px[c * 4 + 1] = Float(min(max((g.pivot - knee) - a + 0.5, 0), 1))
                px[c * 4 + 2] = Float(min(max(a - (g.pivot + knee) + 0.5, 0), 1))
            }
            let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
            return laid(CIImage(bitmapData: data, bytesPerRow: g.tx * 16, size: CGSize(width: g.tx, height: g.ty), format: .RGBAf, colorSpace: nil), g, over: e)
        }
        let args: [Any] = [guide ?? linear] + cells + [Float(lo), Float(hi), Float(middleGrey), Float(bins), Float(guide == nil ? 0 : 1), Float(shift)]
        return kernel.apply(extent: e, arguments: args)?.matchedToWorkingSpace(from: EditRenderer.linearSRGB)?.cropped(to: e)
    }

    /// Show Tone Map's Change: how far `after` moved from `before` (each pixel's luminance, in
    /// stops), blue where darkened and orange where brightened, clear where unchanged; full at
    /// `changeFull` stops, `MaskOverlay.opacity` at most, so the picture shows through.
    static func change(from before: CIImage, to after: CIImage) -> CIImage? {
        guard let kernel = kernels["toneChange"] else { return nil }
        let e = before.extent
        return kernel.apply(extent: e, arguments: [before, after, Float(changeFull), Float(MaskOverlay.opacity + 0.25)])?.cropped(to: e)
    }

    /// The change Show Tone Map's colour is full at, stops: small moves (a tenth) still show.
    static let changeFull = 1.0

    private static let kernels = MetalKernels.colorKernels(source, label: "Smart contrast")
    private static let kernel: CIColorKernel? = kernels["areaTone"]

    static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    [[stitchable]] float4 areaTone(coreimage::sample_t p, coreimage::sample_t guide, coreimage::sample_t hold,
                                   coreimage::sample_t g0, coreimage::sample_t g1,
                                   coreimage::sample_t g2, coreimage::sample_t g3,
                                   coreimage::sample_t l0, coreimage::sample_t l1,
                                   coreimage::sample_t l2, coreimage::sample_t l3, float lo, float hi, float grey, float bins,
                                   float isBase, float shift, float holdShare, float black, float blackWidth) {
        float y = isBase > 0.5 ? guide.r * exp2(shift) : dot(guide.rgb, float3(0.2126, 0.7152, 0.0722));
        float z = clamp((log2(max(y, 1e-6) / grey) - lo) / (hi - lo), 0.0, 1.0) * bins - 0.5;
        float4 g = float4(g0.r, g1.r, g2.r, g3.r), l = float4(l0.r, l1.r, l2.r, l3.r);
        float4 w = max(1.0 - abs(float4(z) - float4(0.0, 1.0, 2.0, 3.0)), 0.0);
        // Under the first bin's centre or over the last's, that bin's alone.
        if (z <= 0.0) { w = float4(1.0, 0.0, 0.0, 0.0); }
        if (z >= bins - 1.0) { w = float4(0.0, 0.0, 0.0, 1.0); }
        // Deepening held back on the Subject and people; a lift faded out toward the photo's black
        // by the pixel's own light; the bright side as it is.
        float total = max(dot(w, float4(1.0)), 1e-6);
        float dark = dot(g, w) / total;
        if (dark < 0.0) { dark *= 1.0 - holdShare * clamp(hold.r, 0.0, 1.0); }
        else {
            float own = log2(max(dot(p.rgb, float3(0.2126, 0.7152, 0.0722)), 1e-6) / grey);
            float t = clamp((own - black) / blackWidth, 0.0, 1.0);
            dark *= t * t * (3.0 - 2.0 * t);
        }
        float gain = dark + dot(l, w) / total;
        return float4(p.rgb * exp2(gain), p.a);
    }

    // Show Tone Map's Areas: c0–c3 per bin (shown luminance, dark zone, bright zone), each pixel
    // picking its bin as `areaTone` does.
    [[stitchable]] float4 areaMap(coreimage::sample_t guide, coreimage::sample_t c0, coreimage::sample_t c1,
                                  coreimage::sample_t c2, coreimage::sample_t c3, float lo, float hi, float grey, float bins,
                                  float isBase, float shift) {
        float y = isBase > 0.5 ? guide.r * exp2(shift) : dot(guide.rgb, float3(0.2126, 0.7152, 0.0722));
        float z = clamp((log2(max(y, 1e-6) / grey) - lo) / (hi - lo), 0.0, 1.0) * bins - 0.5;
        float4 w = max(1.0 - abs(float4(z) - float4(0.0, 1.0, 2.0, 3.0)), 0.0);
        if (z <= 0.0) { w = float4(1.0, 0.0, 0.0, 0.0); }
        if (z >= bins - 1.0) { w = float4(0.0, 0.0, 0.0, 1.0); }
        float3 c = (c0.rgb * w.x + c1.rgb * w.y + c2.rgb * w.z + c3.rgb * w.w) / max(dot(w, float4(1.0)), 1e-6);
        float3 grey3 = float3(c.r);
        float3 tinted = mix(grey3, grey3 * float3(0.35, 0.6, 1.6), 0.85 * c.g);
        tinted = mix(tinted, grey3 * float3(1.6, 0.85, 0.3), 0.85 * c.b);
        return float4(clamp(tinted, 0.0, 1.0), 1.0);
    }

    // Show Tone Map's Change: blue darkened, orange brightened, by stops of luminance moved.
    [[stitchable]] float4 toneChange(coreimage::sample_t before, coreimage::sample_t after, float full, float opacity) {
        float3 k = float3(0.2126, 0.7152, 0.0722);
        float d = log2(max(dot(after.rgb, k), 1e-6) / max(dot(before.rgb, k), 1e-6));
        float a = opacity * pow(clamp(abs(d) / full, 0.0, 1.0), 0.6);
        float3 c = d < 0.0 ? float3(0.15, 0.45, 1.0) : float3(1.0, 0.55, 0.1);
        return float4(c * a, a);
    }
    """
}
