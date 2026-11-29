import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// Film looks: a whole-picture colour and tone style (`EditSettings.look`), faded in by
/// `EditSettings.lookAmount`.
///
/// Each look is a recipe (`Recipe`) of simple, smooth steps: per-hue shifts, saturation, a
/// contrast S-curve or tone curve, split toning, and black/white points, or a black-and-white
/// channel mix. The recipe is baked into a 3D colour table (`cubeData`) in gamma-encoded Display
/// P3, the gamut the edit is saved in, and Core Image applies it with trilinear interpolation.
/// Intensity mixes the table with the identity table, so 0 is exactly no change, and the preview
/// and the saved photo match (no radius, nothing measured).
///
/// To add a look: add a case, give it a `name`, `summary` and `recipe`. Saved edits store the
/// raw value, so never rename a case.
public enum FilmLook: String, Codable, CaseIterable, Identifiable, Sendable {
    case chrome, slide, softSlide, portrait, negative, pastelNeg, retroSlide, golden, cine, bleach, mono, monoRed, sepia

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .chrome: return "Chrome"
        case .slide: return "Vivid Slide"
        case .softSlide: return "Soft Slide"
        case .portrait: return "Portrait"
        case .negative: return "Negative"
        case .pastelNeg: return "Pastel Neg"
        case .retroSlide: return "Retro Slide"
        case .golden: return "Golden"
        case .cine: return "Cine"
        case .bleach: return "Bleach"
        case .mono: return "Mono"
        case .monoRed: return "Mono Red"
        case .sepia: return "Sepia"
        }
    }

    public var summary: String {
        switch self {
        case .chrome: return "Muted colour, firm shadows, deep blues."
        case .slide: return "Saturated, punchy slide film: rich blues and greens."
        case .softSlide: return "Gentle contrast, flattering skin, clean blues."
        case .portrait: return "Low contrast and saturation, smooth skin."
        case .negative: return "A print from negative film: teal shadows, warm highlights, hard edges."
        case .pastelNeg: return "Soft, warm portrait negative: peachy skin, pastel greens and blues, gentle highlights."
        case .retroSlide: return "Vintage slide film: deep contrast, crimson reds, dense blue skies."
        case .golden: return "Warm consumer film: golden cast, rich yellows and oranges, sunny skin."
        case .cine: return "Flat and muted, with lifted blacks, like a graded film."
        case .bleach: return "Hard contrast with almost no colour."
        case .mono: return "Black and white with rich tones."
        case .monoRed: return "Black and white through a red filter: darker skies, brighter skin."
        case .sepia: return "Warm-toned black and white."
        }
    }

    public var isMonochrome: Bool { recipe.mono != nil }

    /// A look's steps, in the order `map` applies them. Values are in gamma-encoded Display P3,
    /// 0…1.
    struct Recipe {
        /// Shifts colours near one hue. `hue` and `width` in degrees (the band fades out over
        /// `width` either side), `shift` in degrees, `saturation` and `value` as multipliers.
        struct HueBand {
            var hue: Double, width: Double, shift: Double = 0, saturation: Double = 1, value: Double = 1
        }

        var bands: [HueBand] = []
        /// Multiplies colour around each pixel's luma (luma kept).
        var saturation = 1.0
        /// −1…1: S-curve around the middle (negative flattens).
        var contrast = 0.0
        /// Extra tone curve (input, output), increasing, applied per channel after the contrast.
        var curve: [(Double, Double)] = []
        /// Added in the shadows and highlights (split toning).
        var shadowTint = SIMD3<Double>.zero
        var highlightTint = SIMD3<Double>.zero
        /// Where 0 and 1 end up: a raised black fades, a lowered white softens.
        var black = 0.0
        var white = 1.0
        /// Black and white: channel weights (normalized). Bands and saturation are skipped.
        var mono: SIMD3<Double>?
        /// How much colour goes near white and near black, as film's dyes run out: 0 keeps it.
        var highlightDesaturation = 0.5
        var shadowDesaturation = 0.25
    }

    var recipe: Recipe {
        typealias Band = Recipe.HueBand
        switch self {
        case .chrome:
            return Recipe(bands: [Band(hue: 210, width: 45, shift: -4, saturation: 1.18, value: 0.88),
                                  Band(hue: 120, width: 60, shift: -12, saturation: 0.7, value: 0.95),
                                  Band(hue: 55, width: 30, shift: -4, saturation: 0.8),
                                  Band(hue: 0, width: 30, shift: 4, saturation: 0.85, value: 0.97)],
                          saturation: 0.78, contrast: 0.32,
                          shadowTint: [-0.012, 0, 0.012], highlightTint: [0.012, 0.006, -0.01])
        case .slide:
            return Recipe(bands: [Band(hue: 220, width: 45, shift: -6, saturation: 1.15, value: 0.86),
                                  Band(hue: 115, width: 55, shift: 8, saturation: 1.15, value: 0.92),
                                  Band(hue: 0, width: 30, shift: -3, saturation: 1.08, value: 0.95),
                                  Band(hue: 30, width: 25, saturation: 0.9, value: 1.03)],
                          saturation: 1.22, contrast: 0.45)
        case .softSlide:
            return Recipe(bands: [Band(hue: 25, width: 25, shift: 2, saturation: 0.88, value: 1.05),
                                  Band(hue: 210, width: 40, shift: -4, saturation: 1.1)],
                          saturation: 1.06, contrast: 0.1, highlightTint: [0.01, 0.005, 0])
        case .portrait:
            return Recipe(bands: [Band(hue: 25, width: 28, shift: 3, saturation: 0.85, value: 1.05),
                                  Band(hue: 120, width: 55, shift: -6, saturation: 0.85)],
                          saturation: 0.86, contrast: -0.08, shadowTint: [-0.005, 0.006, 0.004], black: 0.02)
        case .negative:
            return Recipe(bands: [Band(hue: 0, width: 30, shift: 10, saturation: 0.95, value: 0.95),
                                  Band(hue: 25, width: 25, shift: 6, saturation: 0.85),
                                  Band(hue: 120, width: 55, shift: -20, saturation: 0.8, value: 0.92),
                                  Band(hue: 210, width: 40, shift: -10, saturation: 0.85, value: 0.95)],
                          saturation: 0.8, contrast: 0.12,
                          curve: [(0, 0), (0.25, 0.22), (0.6, 0.62), (0.85, 0.92), (1, 1)],
                          shadowTint: [-0.03, 0, 0.015], highlightTint: [0.03, 0, -0.02], black: 0.03, white: 0.97)
        case .pastelNeg:
            return Recipe(bands: [Band(hue: 25, width: 30, shift: 3, saturation: 0.9, value: 1.06),
                                  Band(hue: 5, width: 25, shift: 6, saturation: 0.9),
                                  Band(hue: 110, width: 55, shift: -10, saturation: 0.8, value: 1.02),
                                  Band(hue: 205, width: 45, shift: -8, saturation: 0.8, value: 1.04),
                                  Band(hue: 50, width: 25, shift: -3, saturation: 0.9)],
                          saturation: 0.88, contrast: -0.1, curve: [(0, 0), (0.7, 0.72), (1, 0.98)],
                          shadowTint: [-0.004, 0.004, 0.006], highlightTint: [0.024, 0.012, -0.012],
                          black: 0.025, white: 0.985)
        case .retroSlide:
            return Recipe(bands: [Band(hue: 0, width: 28, shift: -4, saturation: 1.2, value: 0.88),
                                  Band(hue: 30, width: 25, shift: -4, saturation: 1.05),
                                  Band(hue: 55, width: 25, shift: -6, saturation: 1.1, value: 0.98),
                                  Band(hue: 110, width: 55, shift: -14, saturation: 0.85, value: 0.85),
                                  Band(hue: 215, width: 50, shift: -6, saturation: 1.12, value: 0.88)],
                          saturation: 1.15, contrast: 0.42,
                          shadowTint: [0.006, 0, -0.006], highlightTint: [0.012, 0.006, -0.012])
        case .golden:
            return Recipe(bands: [Band(hue: 40, width: 30, shift: -2, saturation: 1.2, value: 1.04),
                                  Band(hue: 60, width: 25, shift: -4, saturation: 1.15, value: 1.02),
                                  Band(hue: 110, width: 55, shift: -18, saturation: 0.88, value: 0.98),
                                  Band(hue: 210, width: 45, shift: -10, saturation: 0.85),
                                  Band(hue: 10, width: 25, shift: 2, saturation: 1.08)],
                          saturation: 1.1, contrast: 0.18,
                          shadowTint: [0.014, 0.004, -0.022], highlightTint: [0.045, 0.024, -0.045], black: 0.015)
        case .cine:
            return Recipe(bands: [Band(hue: 120, width: 55, shift: -6, saturation: 0.85),
                                  Band(hue: 210, width: 45, shift: -8, saturation: 0.9)],
                          saturation: 0.62, contrast: -0.22,
                          shadowTint: [-0.02, 0.008, 0.02], highlightTint: [0.012, 0.006, -0.006],
                          black: 0.035, white: 0.96)
        case .bleach:
            return Recipe(saturation: 0.35, contrast: 0.65, shadowTint: [-0.006, 0, 0.006], black: 0.01)
        case .mono:
            return Recipe(contrast: 0.25, mono: [0.35, 0.5, 0.15])
        case .monoRed:
            return Recipe(contrast: 0.4, mono: [0.62, 0.38, 0])
        case .sepia:
            return Recipe(contrast: 0.15, shadowTint: [0.02, 0, -0.02], highlightTint: [0.03, 0.01, -0.03],
                          black: 0.02, mono: [0.3, 0.55, 0.15])
        }
    }

    // MARK: Colour

    /// The look at full strength for one gamma-encoded Display P3 colour (0…1 each).
    public func map(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        Self.map(rgb, recipe)
    }

    static func map(_ input: SIMD3<Double>, _ r: Recipe) -> SIMD3<Double> {
        var c = input.clamped(lowerBound: .zero, upperBound: .one)
        if let w = r.mono {
            let y = (c * w).sum() / w.sum()
            c = SIMD3(repeating: y)
        } else {
            if !r.bands.isEmpty {
                var (h, s, v) = hsv(c)
                var dh = 0.0, ks = 1.0, kv = 1.0
                for band in r.bands {
                    let d = abs((h * 360 - band.hue + 540).truncatingRemainder(dividingBy: 360) - 180)
                    guard d < band.width else { continue }
                    // Raised cosine across the band, and nothing for near-greys, so neutrals stay put.
                    let weight = (0.5 + 0.5 * cos(.pi * d / band.width)) * smooth(0, 0.25, s)
                    dh += weight * band.shift / 360
                    ks *= 1 + weight * (band.saturation - 1)
                    kv *= 1 + weight * (band.value - 1)
                }
                h = (h + dh + 1).truncatingRemainder(dividingBy: 1)
                c = rgb(h, min(max(s * ks, 0), 1), min(max(v * kv, 0), 1))
            }
            if r.saturation != 1 {
                let y = luma(c)
                c = (SIMD3(repeating: y) + (c - SIMD3(repeating: y)) * r.saturation).clamped(lowerBound: .zero, upperBound: .one)
            }
        }
        if r.contrast != 0 {
            c = SIMD3(sCurve(c.x, r.contrast), sCurve(c.y, r.contrast), sCurve(c.z, r.contrast))
        }
        if !r.curve.isEmpty {
            c = SIMD3(interpolate(c.x, r.curve), interpolate(c.y, r.curve), interpolate(c.z, r.curve))
        }
        if r.highlightDesaturation > 0 || r.shadowDesaturation > 0 {
            let y = luma(c)
            let k = 1 - r.highlightDesaturation * smooth(0.8, 1, y) - r.shadowDesaturation * (1 - smooth(0, 0.15, y))
            c = SIMD3(repeating: y) + (c - SIMD3(repeating: y)) * max(k, 0)
        }
        if r.shadowTint != .zero || r.highlightTint != .zero {
            let y = luma(c)
            c += (1 - smooth(0, 0.55, y)) * r.shadowTint + smooth(0.45, 1, y) * r.highlightTint
        }
        c = r.black + (r.white - r.black) * c
        return c.clamped(lowerBound: .zero, upperBound: .one)
    }

    // MARK: Colour table

    /// Points along each side of the colour table.
    public static let cubeSize = 33

    /// The colour table for `CIColorCubeWithColorSpace` (RGBA floats, red fastest), mixed with
    /// the identity by `amount` (0…1).
    public func cubeData(amount: Double) -> Data {
        Self.blend(Self.tables.full(self), size: Self.cubeSize, amount: amount)
    }

    /// A full-strength table (`size`³ colours, red fastest) mixed with the identity by `amount`,
    /// as RGBA floats for `CIColorCubeWithColorSpace`.
    static func blend(_ full: [SIMD3<Float>], size n: Int, amount: Double) -> Data {
        let k = Float(min(max(amount, 0), 1))
        var out = [Float](repeating: 1, count: n * n * n * 4)
        var i = 0
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    let id = SIMD3<Float>(Float(r), Float(g), Float(b)) / Float(n - 1)
                    let v = id + (full[i] - id) * k
                    out[i * 4] = v.x
                    out[i * 4 + 1] = v.y
                    out[i * 4 + 2] = v.z
                    i += 1
                }
            }
        }
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// `image` with this look at `amount` (0…1).
    ///
    /// - Parameter white: where the brightest value in `image` sits (sRGB-encoded, after the
    ///   tone curve). The table only covers 0…1, so first a film-like shoulder eases the top of
    ///   the range, headroom included, into white instead of clipping it.
    public func apply(to image: CIImage, amount: Double, white: Double = 1) -> CIImage {
        guard amount > 0.001 else { return image }
        return Self.applyTable(Self.shoulder(image, amount: amount, white: white), data: Self.tables.blended(self, amount: amount),
                               size: Self.cubeSize, colorSpace: EditRenderer.displayP3)
    }

    static func applyTable(_ image: CIImage, data: Data, size: Int, colorSpace: CGColorSpace) -> CIImage {
        let f = CIFilter.colorCubeWithColorSpace()
        f.inputImage = image
        f.cubeDimension = Float(size)
        f.cubeData = data
        f.colorSpace = colorSpace
        return f.outputImage?.cropped(to: image.extent) ?? image
    }

    /// Identity below a knee (lower as `amount` rises: 88 % sRGB at full strength), then an
    /// extended-Reinhard shoulder that meets white at `white`, the brightest value present.
    static func shoulder(_ image: CIImage, amount: Double, white: Double) -> CIImage {
        let knee = 1 - 0.12 * min(max(amount, 0), 1)
        let end = max(white, 1.02)
        guard knee < 0.999 else { return image }
        let samples = EditRenderer.curveSamples { v in shoulderValue(v, knee: knee, end: end) }
        return EditRenderer.applyCurve(samples, to: image)
    }

    static func shoulderValue(_ v: Double, knee: Double, end: Double) -> Double {
        guard v > knee else { return v }
        guard v < end else { return 1 }
        let x = (v - knee) / (1 - knee), xw = (end - knee) / (1 - knee)
        return knee + (1 - knee) * x * (1 + x / (xw * xw)) / (1 + x)
    }

    /// Full-strength tables, built once per look, and the last blend (a slider drag asks for a
    /// new one per frame; preview and detail renders often ask for the same one).
    private final class Tables: @unchecked Sendable {
        private var full: [FilmLook: [SIMD3<Float>]] = [:]
        private var last: (look: FilmLook, amount: Double, data: Data)?
        private let lock = NSLock()

        func full(_ look: FilmLook) -> [SIMD3<Float>] {
            lock.lock()
            defer { lock.unlock() }
            if let table = full[look] { return table }
            let n = FilmLook.cubeSize, recipe = look.recipe
            var table: [SIMD3<Float>] = []
            table.reserveCapacity(n * n * n)
            for b in 0..<n {
                for g in 0..<n {
                    for r in 0..<n {
                        let id = SIMD3<Double>(Double(r), Double(g), Double(b)) / Double(n - 1)
                        let v = FilmLook.map(id, recipe)
                        table.append(SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z)))
                    }
                }
            }
            full[look] = table
            return table
        }

        func blended(_ look: FilmLook, amount: Double) -> Data {
            lock.lock()
            if let last, last.look == look, last.amount == amount {
                lock.unlock()
                return last.data
            }
            lock.unlock()
            let data = look.cubeData(amount: amount)
            lock.lock()
            last = (look, amount, data)
            lock.unlock()
            return data
        }
    }

    private static let tables = Tables()

    // MARK: Helpers

    private static func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// x + c·(smoothstep(x) − x): an S-curve through 0, ½ and 1, monotonic for −1…1.
    static func sCurve(_ x: Double, _ c: Double) -> Double {
        x + c * (x * x * (3 - 2 * x) - x)
    }

    private static func interpolate(_ x: Double, _ points: [(Double, Double)]) -> Double {
        guard let first = points.first, let last = points.last else { return x }
        if x <= first.0 { return first.1 }
        if x >= last.0 { return last.1 }
        var k = 0
        while k < points.count - 2, x > points[k + 1].0 { k += 1 }
        let (x0, y0) = points[k], (x1, y1) = points[k + 1]
        return y0 + (y1 - y0) * (x - x0) / (x1 - x0)
    }

    private static func luma(_ c: SIMD3<Double>) -> Double { SRGB.luma(c.x, c.y, c.z) }

    /// Hue 0…1 (0 red), saturation and value.
    static func hsv(_ c: SIMD3<Double>) -> (Double, Double, Double) {
        let mx = c.max(), mn = c.min(), d = mx - mn
        guard d > 1e-9 else { return (0, 0, mx) }
        var h: Double
        if c.x == mx {
            h = (c.y - c.z) / d
        } else if c.y == mx {
            h = 2 + (c.z - c.x) / d
        } else {
            h = 4 + (c.x - c.y) / d
        }
        h = (h / 6 + 1).truncatingRemainder(dividingBy: 1)
        return (h, d / mx, mx)
    }

    static func rgb(_ h: Double, _ s: Double, _ v: Double) -> SIMD3<Double> {
        let h6 = h * 6, i = Int(h6.rounded(.down)) % 6, f = h6 - h6.rounded(.down)
        let p = v * (1 - s), q = v * (1 - s * f), t = v * (1 - s * (1 - f))
        switch i {
        case 0: return [v, t, p]
        case 1: return [q, v, p]
        case 2: return [p, v, t]
        case 3: return [p, q, v]
        case 4: return [t, p, v]
        default: return [v, p, q]
        }
    }
}
