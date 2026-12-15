import CoreImage
import Foundation
import simd

// The Color tool's colour editor (prototype, Dec 14 2026): Capture One's Color Editor (ranges
// picked from the photo, each with its own Hue, Saturation and Lightness and a Uniformity that
// compresses the range toward the picked colour) and DaVinci Resolve's colour page (the six
// hue/saturation/luminance curves, the Color Warper's hue–saturation mesh, Color Density, an
// Offset wheel), in one pass of a Metal kernel in Oklab.

// MARK: - Oklab

/// Björn Ottosson's Oklab, from and to linear sRGB (extended: negative and over-white values
/// carry through). Hue in degrees round the a–b plane: red about 29°, yellow 110°, green 142°,
/// cyan 195°, blue 264°, magenta 328°.
public enum Oklab {
    public static func fromLinear(_ c: SIMD3<Double>) -> SIMD3<Double> {
        let l = 0.4122214708 * c.x + 0.5363325363 * c.y + 0.0514459929 * c.z
        let m = 0.2119034982 * c.x + 0.6806995451 * c.y + 0.1073969566 * c.z
        let s = 0.0883024619 * c.x + 0.2817188376 * c.y + 0.6299787005 * c.z
        let (l_, m_, s_) = (signedCbrt(l), signedCbrt(m), signedCbrt(s))
        return SIMD3(0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_,
                     1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_,
                     0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_)
    }

    public static func toLinear(_ lab: SIMD3<Double>) -> SIMD3<Double> {
        let l_ = lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z
        let m_ = lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z
        let s_ = lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z
        let (l, m, s) = (l_ * l_ * l_, m_ * m_ * m_, s_ * s_ * s_)
        return SIMD3(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                     -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                     -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s)
    }

    static func signedCbrt(_ x: Double) -> Double { x < 0 ? -pow(-x, 1 / 3.0) : pow(x, 1 / 3.0) }

    /// Lightness, chroma and hue (degrees, 0…360) of a linear sRGB colour.
    public static func lch(linear c: SIMD3<Double>) -> (l: Double, c: Double, h: Double) {
        let lab = fromLinear(c)
        var h = atan2(lab.z, lab.y) * 180 / .pi
        if h < 0 { h += 360 }
        return (lab.x, hypot(lab.y, lab.z), h)
    }

    /// Of an sRGB-encoded colour.
    public static func lch(encoded c: SIMD3<Double>) -> (l: Double, c: Double, h: Double) {
        lch(linear: SIMD3(signedDecode(c.x), signedDecode(c.y), signedDecode(c.z)))
    }

    /// The sRGB-encoded colour of an Oklab lightness, chroma and hue, its chroma lowered until it
    /// fits sRGB: for drawing the editor's wheels, curves and swatches.
    public static func displayColor(l: Double, c: Double, h: Double) -> SIMD3<Double> {
        let a = h * .pi / 180
        func at(_ chroma: Double) -> SIMD3<Double> { toLinear(SIMD3(l, chroma * cos(a), chroma * sin(a))) }
        func fits(_ v: SIMD3<Double>) -> Bool { v.min() >= -1e-5 && v.max() <= 1 + 1e-5 }
        var lin = at(c)
        if !fits(lin) {
            // The most chroma that fits, by halves.
            var lo = 0.0, hi = c
            for _ in 0..<18 {
                let mid = (lo + hi) / 2
                if fits(at(mid)) { lo = mid } else { hi = mid }
            }
            lin = at(lo)
        }
        let clamped = simd_clamp(lin, SIMD3(repeating: 0), SIMD3(repeating: 1))
        return SIMD3(SRGB.encode(clamped.x), SRGB.encode(clamped.y), SRGB.encode(clamped.z))
    }

    static func signedDecode(_ v: Double) -> Double { v < 0 ? -SRGB.decode(-v) : SRGB.decode(v) }
    static func signedEncode(_ v: Double) -> Double { v < 0 ? -SRGB.encode(-v) : SRGB.encode(v) }
}

// MARK: - Ranges (Capture One's Color Editor)

/// A colour range of the editor: a slice of the hue wheel (a full-strength core and a soft
/// falloff either side), limited to a band of chroma and of lightness, and what it does to the
/// colours in it. Picked from the photo, or one of the presets.
public struct ColorRange: Codable, Equatable, Sendable, Identifiable {
    public var id = UUID()
    public var name: String
    public var isEnabled = true

    // Selection, in Oklab.
    /// The slice's middle, degrees.
    public var hue: Double
    /// Half the full-strength core, degrees (0…90).
    public var width: Double = 15
    /// How far beyond the core it fades to nothing, degrees (2…120).
    public var falloff: Double = 25
    /// The chroma band (Oklab C, 0…`maxChroma`; 0 and the top are unlimited: the greys are left
    /// out by the kernel either way).
    public var chromaLow: Double = 0
    public var chromaHigh: Double = ColorStudio.maxChroma
    /// The lightness band (Oklab L, 0…1; 0 and 1 are unlimited).
    public var lightLow: Double = 0
    public var lightHigh: Double = 1
    /// How softly the chroma and lightness bands end, 0…1.
    public var softness: Double = 0.5

    // Adjustments, −1…1.
    /// Turns the range round the wheel, ±1 is ±60°.
    public var hueShift: Double = 0
    /// Toward grey (−1) or twice the chroma (+1).
    public var saturation: Double = 0
    /// Darker or lighter, ±1 a stop, keeping hue and chroma (Oklab).
    public var lightness: Double = 0

    // Uniformity (Capture One's skin tone tool, for any colour), 0…1: the range's colours pulled
    // toward its picked colour, so it reads as one even colour.
    public var hueUniformity: Double = 0
    public var saturationUniformity: Double = 0
    public var lightnessUniformity: Double = 0
    /// The picked colour's chroma and lightness (its hue is `hue`): what Uniformity pulls toward.
    public var targetChroma: Double = 0.1
    public var targetLightness: Double = 0.65

    public init(name: String, hue: Double) {
        self.name = name
        self.hue = hue
    }

    /// Changes no colour.
    public var isNeutral: Bool {
        [hueShift, saturation, lightness, hueUniformity, saturationUniformity, lightnessUniformity]
            .allSatisfy { abs($0) <= 0.001 } || !isEnabled
    }

    /// A range round a colour picked in the photo (sRGB-encoded): a narrow slice at its hue, its
    /// chroma well inside the band.
    public static func picked(_ encoded: SIMD3<Double>, name: String = "Picked") -> ColorRange {
        let p = Oklab.lch(encoded: encoded)
        var r = ColorRange(name: name, hue: p.h)
        (r.width, r.falloff) = (10, 22)
        r.chromaLow = max(min(p.c * 0.35, 0.08), 0.012)
        r.chromaHigh = min(p.c * 2.4 + 0.05, ColorStudio.maxChroma)
        (r.targetChroma, r.targetLightness) = (p.c, p.l)
        return r
    }

    /// Capture One's Basic colours (and the mixer's), and Skin.
    public enum Preset: String, CaseIterable, Identifiable, Sendable {
        case red, orange, yellow, green, aqua, blue, purple, magenta, skin
        public var id: String { rawValue }
        public var name: String { rawValue.capitalized }
        /// The colour it's centred on, sRGB-encoded.
        public var swatch: SIMD3<Double> {
            switch self {
            case .red: return [1, 0.1, 0.1]
            case .orange: return [1, 0.5, 0.05]
            case .yellow: return [1, 0.9, 0.1]
            case .green: return [0.2, 0.8, 0.2]
            case .aqua: return [0.1, 0.8, 0.85]
            case .blue: return [0.15, 0.3, 1]
            case .purple: return [0.55, 0.2, 1]
            case .magenta: return [1, 0.15, 0.8]
            case .skin: return [0.86, 0.64, 0.52]
            }
        }

        public var range: ColorRange {
            let p = Oklab.lch(encoded: swatch)
            var r = ColorRange(name: name, hue: p.h)
            if self == .skin {
                (r.width, r.falloff, r.chromaLow, r.chromaHigh) = (8, 18, 0.025, 0.17)
            } else {
                (r.width, r.falloff) = (12, 30)
            }
            (r.targetChroma, r.targetLightness) = (p.c, p.l)
            return r
        }
    }
}

// MARK: - Curves (Resolve's)

/// One of Resolve's six colour curves: a flat line (no change) bent by points.
public struct ColorCurve: Codable, Equatable, Sendable {
    public enum Kind: String, CaseIterable, Codable, Identifiable, Sendable {
        case hueHue, hueSat, hueLum, lumSat, satSat, satLum
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .hueHue: return "Hue vs Hue"
            case .hueSat: return "Hue vs Sat"
            case .hueLum: return "Hue vs Lum"
            case .lumSat: return "Lum vs Sat"
            case .satSat: return "Sat vs Sat"
            case .satLum: return "Sat vs Lum"
            }
        }
        public var short: String {
            switch self {
            case .hueHue: return "H·H"
            case .hueSat: return "H·S"
            case .hueLum: return "H·L"
            case .lumSat: return "L·S"
            case .satSat: return "S·S"
            case .satLum: return "S·L"
            }
        }
        /// Across hue: wraps round.
        public var periodic: Bool { self == .hueHue || self == .hueSat || self == .hueLum }
        /// Where a colour sits across this curve.
        public func x(l: Double, c: Double, h: Double) -> Double {
            switch self {
            case .hueHue, .hueSat, .hueLum: return h / 360
            case .lumSat: return min(max(l, 0), 1)
            case .satSat, .satLum: return min(max(c / ColorStudio.maxChroma, 0), 1)
            }
        }

        /// What the curve's height does, for the editor's readout.
        public var effect: String {
            switch self {
            case .hueHue: return "Turns hue, ±60°"
            case .hueSat, .lumSat, .satSat: return "Saturation, ×0 to ×2"
            case .hueLum, .satLum: return "Lightness, ±1 stop"
            }
        }
    }

    public struct Point: Codable, Equatable, Sendable {
        /// Across: hue as a fraction of the wheel (from 0°), lightness, or chroma over `maxChroma`; 0…1.
        public var x: Double
        /// −1…1: no change at 0.
        public var y: Double
        public init(x: Double, y: Double) { (self.x, self.y) = (x, y) }
    }

    public var points: [Point] = []

    /// Where Resolve pins a hue curve's first bend: the six main hues (red, yellow, green, cyan,
    /// blue, magenta), as fractions of the Oklab wheel.
    public static let hueAnchors: [Double] = [29.2, 109.8, 142.5, 194.8, 264.1, 328.4].map { $0 / 360 }

    public init(points: [Point] = []) { self.points = points.sorted { $0.x < $1.x } }

    public var isFlat: Bool { points.allSatisfy { abs($0.y) <= 0.001 } }

    /// Monotone cubic (Fritsch–Carlson, so no overshoot) through the points: wrapping when
    /// `periodic`, else flat beyond the ends.
    public func value(at x: Double, periodic: Bool) -> Double {
        let p = points.sorted { $0.x < $1.x }
        guard let first = p.first, let last = p.last else { return 0 }
        guard p.count > 1 else { return first.y }
        var xs = p.map(\.x), ys = p.map(\.y)
        var x = x
        if periodic {
            x = x - floor(x)
            xs = [last.x - 1] + xs + [first.x + 1]
            ys = [last.y] + ys + [first.y]
        } else {
            if x <= first.x { return first.y }
            if x >= last.x { return last.y }
        }
        let n = xs.count
        var d = [Double](repeating: 0, count: n - 1)
        for i in 0..<(n - 1) { d[i] = (ys[i + 1] - ys[i]) / max(xs[i + 1] - xs[i], 1e-9) }
        var m = [Double](repeating: 0, count: n)
        m[0] = d[0]
        m[n - 1] = d[n - 2]
        for i in 1..<(n - 1) { m[i] = d[i - 1] * d[i] <= 0 ? 0 : (d[i - 1] + d[i]) / 2 }
        for i in 0..<(n - 1) where abs(d[i]) < 1e-12 {
            (m[i], m[i + 1]) = (0, 0)
        }
        for i in 0..<(n - 1) where abs(d[i]) >= 1e-12 {
            let a = m[i] / d[i], b = m[i + 1] / d[i], s = a * a + b * b
            if s > 9 {
                let t = 3 / s.squareRoot()
                (m[i], m[i + 1]) = (t * a * d[i], t * b * d[i])
            }
        }
        let i = max(0, min(n - 2, (xs.lastIndex { $0 <= x } ?? 0)))
        let h = max(xs[i + 1] - xs[i], 1e-9), t = (x - xs[i]) / h
        let t2 = t * t, t3 = t2 * t
        return (2 * t3 - 3 * t2 + 1) * ys[i] + (t3 - 2 * t2 + t) * h * m[i]
            + (-2 * t3 + 3 * t2) * ys[i + 1] + (t3 - t2) * h * m[i + 1]
    }

    /// `count` samples evenly from 0 to 1 (both ends), clamped to −1…1.
    public func samples(_ count: Int, periodic: Bool) -> [Double] {
        (0..<count).map { min(max(value(at: Double($0) / Double(count - 1), periodic: periodic), -1), 1) }
    }
}

// MARK: - Warp (Resolve's Color Warper)

/// A hue–chroma mesh over the Oklab wheel: 12 spokes (every 30° from 0°) by 4 rings (chroma
/// `ringChroma` apart, the middle pinned). Each node moves on the a–b plane, and can lighten or
/// darken; colours between nodes move by the mix of the four round them.
public struct ColorWarp: Codable, Equatable, Sendable {
    public static let spokes = 12, rings = 4
    public static let ringChroma = 0.08

    public struct Node: Hashable, Sendable {
        public let spoke: Int, ring: Int
        public init(spoke: Int, ring: Int) { (self.spoke, self.ring) = ((spoke % 12 + 12) % 12, ring) }
        /// Where it sits unmoved, Oklab a and b.
        public var home: SIMD2<Double> {
            let a = Double(spoke) * 30 * .pi / 180, c = Double(ring) * ColorWarp.ringChroma
            return SIMD2(c * cos(a), c * sin(a))
        }
        public static var all: [Node] {
            (1...ColorWarp.rings).flatMap { r in (0..<ColorWarp.spokes).map { Node(spoke: $0, ring: r) } }
        }
    }

    /// Each moved node's offset: Oklab a, b, and lightness in stops.
    private var offsets: [Node: SIMD3<Double>] = [:]

    public init() {}

    public subscript(node: Node) -> SIMD3<Double> {
        get { offsets[node] ?? .zero }
        set { offsets[node] = simd_length(newValue) < 1e-5 ? nil : newValue }
    }

    public var isIdentity: Bool { offsets.isEmpty }
    public var movedNodes: Int { offsets.count }

    public init(from decoder: Decoder) throws {
        let all = try decoder.singleValueContainer().decode([String: [Double]].self)
        for (key, v) in all {
            let parts = key.split(separator: ",").compactMap { Int($0) }
            guard parts.count == 2, v.count == 3, (1...Self.rings).contains(parts[1]) else { continue }
            self[Node(spoke: parts[0], ring: parts[1])] = SIMD3(v[0], v[1], v[2])
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(Dictionary(uniqueKeysWithValues: offsets.map { ("\($0.key.spoke),\($0.key.ring)", [$0.value.x, $0.value.y, $0.value.z]) }))
    }
}

// MARK: - The editor

/// Everything the colour editor sets: its ranges, curves, warp, Density and the Offset wheel.
public struct ColorStudio: Codable, Equatable, Sendable {
    public static let maxRanges = 8
    /// The chroma at the wheels' rims (about sRGB blue's).
    public static let maxChroma = 0.32

    public var ranges: [ColorRange] = []
    private var curveTable: [String: ColorCurve] = [:]
    public var warp = ColorWarp()
    /// Resolve's Color Density, −1…1: richer colours made deeper (as subtractive film dyes are),
    /// or lighter and paler.
    public var density: Double = 0
    /// The Offset wheel: one tint and lift over every tone (the Balance page's fourth wheel).
    public var master = ColorGrading.Wheel()

    /// Not saved: the editor's Show Range, the picture grey but for this range's colours.
    public var showing: UUID?

    public init() {}

    public subscript(kind: ColorCurve.Kind) -> ColorCurve {
        get { curveTable[kind.rawValue] ?? ColorCurve() }
        set { curveTable[kind.rawValue] = newValue.points.isEmpty ? nil : newValue }
    }

    /// Nothing set at all: the edit stores none.
    public var isIdentity: Bool {
        ranges.isEmpty && curveTable.isEmpty && warp.isIdentity && abs(density) <= 0.001 && master.isIdentity
    }

    /// Changes no colour (and shows no range).
    public var isNeutral: Bool {
        ranges.allSatisfy(\.isNeutral) && !usesCurves && warp.isIdentity && abs(density) <= 0.001
            && master.isIdentity && showing == nil
    }

    var usesCurves: Bool { curveTable.values.contains { !$0.isFlat } }

    private enum CodingKeys: String, CodingKey { case ranges, curves, warp, density, master }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ranges = try c.decodeIfPresent([ColorRange].self, forKey: .ranges) ?? []
        let curves = try c.decodeIfPresent([String: ColorCurve].self, forKey: .curves) ?? [:]
        curveTable = curves.filter { ColorCurve.Kind(rawValue: $0.key) != nil }
        warp = try c.decodeIfPresent(ColorWarp.self, forKey: .warp) ?? ColorWarp()
        density = try c.decodeIfPresent(Double.self, forKey: .density) ?? 0
        master = try c.decodeIfPresent(ColorGrading.Wheel.self, forKey: .master) ?? ColorGrading.Wheel()
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if !ranges.isEmpty { try c.encode(ranges, forKey: .ranges) }
        if !curveTable.isEmpty { try c.encode(curveTable, forKey: .curves) }
        if !warp.isIdentity { try c.encode(warp, forKey: .warp) }
        if abs(density) > 0.001 { try c.encode(density, forKey: .density) }
        if !master.isIdentity { try c.encode(master, forKey: .master) }
    }

    /// How strongly a range takes a colour (linear sRGB), 0…1: what Show Range shows.
    public func weight(of range: ColorRange, linear: SIMD3<Double>) -> Double {
        let p = Oklab.lch(linear: linear)
        return Self.weight(packed(range), l: p.l, c: p.c, h: p.h)
    }
}

// MARK: - Rendering

extension ColorStudio {
    /// The table the kernel reads: `tableWidth` × `tableHeight` RGBA floats.
    /// - rows 0–5: the curves (`ColorCurve.Kind` order), `curveSamples` across, in red.
    /// - rows 6–10: the warp's rings 0 (the pinned middle) to 4, 13 spokes across (the last is
    ///   the first again, so the sampler wraps), offsets in red, green, blue.
    /// - row 11: the enabled ranges, 4 texels each (`packed`).
    static let curveSamples = 65, tableWidth = 65, tableHeight = 12
    static let warpRow = 6, rangeRow = 11

    /// A range as its kernel texels: (hue turns, width, falloff, softness) in turns,
    /// (chroma low, high, light low, high), (hue shift turns, saturation, lightness, hue uniformity),
    /// (saturation uniformity, lightness uniformity, target chroma, target lightness).
    func packed(_ r: ColorRange) -> [SIMD4<Double>] {
        [SIMD4(r.hue / 360, r.width / 360, max(r.falloff, 1) / 360, r.softness),
         SIMD4(r.chromaLow <= 1e-4 ? -9 : r.chromaLow, r.chromaHigh >= Self.maxChroma - 1e-4 ? 9 : r.chromaHigh,
               r.lightLow <= 1e-4 ? -9 : r.lightLow, r.lightHigh >= 1 - 1e-4 ? 9 : r.lightHigh),
         SIMD4(r.hueShift / 6, r.saturation, r.lightness, r.hueUniformity),
         SIMD4(r.saturationUniformity, r.lightnessUniformity, r.targetChroma, r.targetLightness)]
    }

    var activeRanges: [ColorRange] { Array(ranges.filter(\.isEnabled).prefix(Self.maxRanges)) }

    /// The table's values, red fastest.
    func table() -> [SIMD4<Double>] {
        var t = [SIMD4<Double>](repeating: .zero, count: Self.tableWidth * Self.tableHeight)
        for (row, kind) in ColorCurve.Kind.allCases.enumerated() {
            let s = self[kind].samples(Self.curveSamples, periodic: kind.periodic)
            for (i, v) in s.enumerated() { t[row * Self.tableWidth + i] = SIMD4(v, 0, 0, 0) }
        }
        for ring in 1...ColorWarp.rings {
            for spoke in 0...ColorWarp.spokes {
                let o = warp[ColorWarp.Node(spoke: spoke, ring: ring)]
                t[(Self.warpRow + ring) * Self.tableWidth + spoke] = SIMD4(o.x, o.y, o.z, 0)
            }
        }
        for (k, r) in activeRanges.enumerated() {
            for (j, v) in packed(r).enumerated() { t[Self.rangeRow * Self.tableWidth + k * 4 + j] = v }
        }
        return t
    }

    func tableImage() -> CIImage {
        // A bitmap's first row is the image's top: rows reversed, so row r sits at y = r + ½.
        let t = table(), w = Self.tableWidth
        let rows = (0..<Self.tableHeight).reversed().flatMap { t[($0 * w)..<($0 * w + w)] }
        let floats = rows.flatMap { [Float($0.x), Float($0.y), Float($0.z), Float($0.w)] }
        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: Self.tableWidth * 16,
                       size: CGSize(width: Self.tableWidth, height: Self.tableHeight), format: .RGBAf, colorSpace: nil)
    }

    /// The Offset wheel's tint and lift, sRGB-encoded, as the other wheels' (`ColorTools`).
    var masterOffset: SIMD4<Double> {
        let t = ColorTools.tint(master)
        return SIMD4(t.x, t.y, t.z, master.luminance * ColorTools.wheelLuminance)
    }

    /// The guide's blur, a fraction of the long edge (about 2 px on a preview, 9 on a whole X-T1 frame).
    static let guideBlur = 0.0015

    /// `image` through the editor; `image` unchanged when it does nothing.
    public func apply(_ image: CIImage) -> CIImage {
        guard !isNeutral, let kernel = Self.kernel else { return image }
        let e = image.extent
        guard let linear = image.matchedFromWorkingSpace(to: EditRenderer.linearSRGB) else { return image }
        let table = tableImage(), tableExtent = table.extent
        let shown = showing.flatMap { id in activeRanges.firstIndex { $0.id == id } } ?? -1
        let info = CIVector(x: CGFloat(activeRanges.count), y: CGFloat(shown), z: CGFloat(min(max(density, -1), 1)), w: 0)
        let m = masterOffset
        let use = CIVector(x: usesCurves ? 1 : 0, y: warp.isIdentity ? 0 : 1, z: master.isIdentity ? 0 : 1, w: 0)
        // Read through a light blur, as Resolve's qualifier is: a pale sky's hue jumps between
        // neighbouring 8-bit values, and a range's falloff would show each jump as a band.
        let guide = linear.clampedToExtent()
            .applyingGaussianBlur(sigma: max(1, Self.guideBlur * max(e.width, e.height))).cropped(to: e)
        guard let out = kernel.apply(extent: e, roiCallback: { i, r in i == 2 ? tableExtent : r },
                                     arguments: [linear, guide, table, info, CIVector(x: m.x, y: m.y, z: m.z, w: m.w), use])
        else { return image }
        return out.matchedToWorkingSpace(from: EditRenderer.linearSRGB)?.cropped(to: e) ?? image
    }

    // MARK: Reference

    /// The kernel's range weight, from its packed texels.
    static func weight(_ p: [SIMD4<Double>], l: Double, c: Double, h: Double) -> Double {
        let off = hueOffset(h / 360, p[0].x) * 360
        let wh = 1 - smoothstep(abs(off), p[0].y * 360, (p[0].y + p[0].z) * 360)
        let fc = 0.05 * p[0].w + 0.005, fl = 0.15 * p[0].w + 0.005
        let wc = smoothstep(c, p[1].x - fc, p[1].x + fc) * (1 - smoothstep(c, p[1].y - fc, p[1].y + fc))
        let wl = smoothstep(l, p[1].z - fl, p[1].z + fl) * (1 - smoothstep(l, p[1].w - fl, p[1].w + fl))
        return wh * wc * wl * smoothstep(c, 0, 0.03)
    }

    /// `a − b` in turns, wrapped to −½…½.
    public static func hueOffset(_ a: Double, _ b: Double) -> Double {
        var d = (a - b).truncatingRemainder(dividingBy: 1)
        if d > 0.5 { d -= 1 }
        if d < -0.5 { d += 1 }
        return d
    }

    /// The table read as the kernel's sampler reads it: linear between texel centres, clamped
    /// at the edges. `x`, `y` in texels (centres at +0.5).
    static func sample(_ t: [SIMD4<Double>], _ x: Double, _ y: Double) -> SIMD4<Double> {
        let fx = min(max(x - 0.5, 0), Double(tableWidth - 1)), fy = min(max(y - 0.5, 0), Double(tableHeight - 1))
        let x0 = Int(fx), y0 = Int(fy), x1 = min(x0 + 1, tableWidth - 1), y1 = min(y0 + 1, tableHeight - 1)
        let tx = fx - Double(x0), ty = fy - Double(y0)
        func at(_ x: Int, _ y: Int) -> SIMD4<Double> { t[y * tableWidth + x] }
        let top = at(x0, y0) * (1 - tx) + at(x1, y0) * tx, bottom = at(x0, y1) * (1 - tx) + at(x1, y1) * tx
        return top * (1 - ty) + bottom * ty
    }

    /// Oklab lightness, chroma and hue in turns.
    private static func lct(_ c: SIMD3<Double>) -> (l: Double, c: Double, h: Double) {
        let lab = Oklab.fromLinear(c)
        var h = atan2(lab.z, lab.y) / (2 * .pi)
        if h < 0 { h += 1 }
        return (lab.x, hypot(lab.y, lab.z), h)
    }

    /// The same as the kernel, one linear sRGB value at a time, for tests and the editor's readouts.
    /// `guide`: the colour round it as the kernel reads it (`apply`'s blurred copy); the value
    /// itself when nil.
    public func reference(linear input: SIMD3<Double>, guide: SIMD3<Double>? = nil) -> SIMD3<Double> {
        guard !isNeutral else { return input }
        let t = table()
        var (l, c, h) = Self.lct(input)
        // What decides how much each part takes: the guide, moved along with the value.
        var (gl, gc, gh) = Self.lct(guide ?? input)
        let (l0, c0) = (l, c)
        var dh = 0.0, ds = 0.0, dl = 0.0, dc = 0.0, dL = 0.0, shown = 0.0
        let showIndex = showing.flatMap { id in activeRanges.firstIndex { $0.id == id } } ?? -1
        for (k, r) in activeRanges.enumerated() {
            let p = packed(r)
            let w = Self.weight(p, l: gl, c: gc, h: gh * 360)
            if k == showIndex { shown = w }
            dh += w * (p[2].x - p[2].w * Self.hueOffset(h, p[0].x))
            ds += w * p[2].y
            dl += w * p[2].z
            dc += w * p[3].x * (p[3].z - c0)
            dL += w * p[3].y * (p[3].w - l0)
        }
        h += dh
        c = max((c + dc) * max(1 + ds, 0), 0)
        l = (l + dL) * pow(2, dl / 3)
        gh += dh
        gc *= max(1 + ds, 0)
        gl *= pow(2, dl / 3)
        if usesCurves {
            let hx = (gh - floor(gh)) * 64 + 0.5
            let lx = min(max(gl, 0), 1) * 64 + 0.5, sx = min(max(gc / Self.maxChroma, 0), 1) * 64 + 0.5
            let hh = Self.sample(t, hx, 0.5).x, hs = Self.sample(t, hx, 1.5).x, hl = Self.sample(t, hx, 2.5).x
            let ls = Self.sample(t, lx, 3.5).x, ss = Self.sample(t, sx, 4.5).x, sl = Self.sample(t, sx, 5.5).x
            let lf = pow(2, (hl + sl) * smoothstep(gc, 0, 0.06) / 3)
            let cf = max(1 + hs, 0) * max(1 + ls, 0) * max(1 + ss, 0)
            h += hh / 6
            gh += hh / 6
            c *= cf
            gc *= cf
            l *= lf
        }
        var a = c * cos(h * 2 * .pi), b = c * sin(h * 2 * .pi)
        if !warp.isIdentity {
            let ring = min(max(gc / ColorWarp.ringChroma, 0), Double(ColorWarp.rings))
            let o = Self.sample(t, (gh - floor(gh)) * 12 + 0.5, Double(Self.warpRow) + 0.5 + ring)
            a += o.x
            b += o.y
            l *= pow(2, o.z / 3)
        }
        if abs(density) > 0.001 {
            let k = min(max(density, -1), 1)
            let sat = min(hypot(a, b) / 0.2, 1.5)
            l *= pow(2, -k * sat * 0.6 / 3)
            a *= 1 + 0.3 * k
            b *= 1 + 0.3 * k
        }
        var lin = Oklab.toLinear(SIMD3(l, a, b))
        // Back into sRGB at the same luminance, as little as needed (never past where it came in).
        let floor = min(input.min(), 0)
        let lo = lin.min(), y = SRGB.luma(lin.x, lin.y, lin.z)
        if lo < floor {
            if y > floor + 1e-6 {
                let k = (y - floor) / (y - lo)
                lin = SIMD3(repeating: y) + (lin - SIMD3(repeating: y)) * k
            } else {
                lin = simd_max(lin, SIMD3(repeating: floor))
            }
        }
        if !master.isIdentity {
            let m = masterOffset
            var e = SIMD3(Oklab.signedEncode(lin.x), Oklab.signedEncode(lin.y), Oklab.signedEncode(lin.z))
            e += SIMD3(m.x, m.y, m.z) + SIMD3(repeating: m.w)
            lin = SIMD3(Oklab.signedDecode(e.x), Oklab.signedDecode(e.y), Oklab.signedDecode(e.z))
        }
        if showIndex >= 0 {
            let grey = SIMD3<Double>(repeating: SRGB.luma(input.x, input.y, input.z) * 0.3)
            lin = grey + (lin - grey) * shown
        }
        return lin
    }

    private static let kernel: CIKernel? = MetalKernels.generalKernels(source, label: "Color studio")["colorStudio"]

    static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    float csCbrt(float x) { return x < 0.0 ? -pow(-x, 1.0 / 3.0) : pow(x, 1.0 / 3.0); }

    float3 csToLab(float3 c) {
        float l = csCbrt(0.4122214708 * c.r + 0.5363325363 * c.g + 0.0514459929 * c.b);
        float m = csCbrt(0.2119034982 * c.r + 0.6806995451 * c.g + 0.1073969566 * c.b);
        float s = csCbrt(0.0883024619 * c.r + 0.2817188376 * c.g + 0.6299787005 * c.b);
        return float3(0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                      1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                      0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s);
    }

    float3 csFromLab(float3 p) {
        float l = p.x + 0.3963377774 * p.y + 0.2158037573 * p.z;
        float m = p.x - 0.1055613458 * p.y - 0.0638541728 * p.z;
        float s = p.x - 0.0894841775 * p.y - 1.2914855480 * p.z;
        l = l * l * l; m = m * m * m; s = s * s * s;
        return float3(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                      -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                      -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s);
    }

    float csEncode(float v) {
        float a = abs(v);
        float e = a <= 0.0031308 ? 12.92 * a : 1.055 * pow(a, 1.0 / 2.4) - 0.055;
        return v < 0.0 ? -e : e;
    }

    float csDecode(float v) {
        float a = abs(v);
        float d = a <= 0.04045 ? a / 12.92 : pow((a + 0.055) / 1.055, 2.4);
        return v < 0.0 ? -d : d;
    }

    float csOffset(float a, float b) {
        float d = a - b;
        d -= floor(d + 0.5);
        return d;
    }

    float4 csTex(coreimage::sampler t, float x, float y) { return t.sample(t.transform(float2(x, y))); }

    [[stitchable]] float4 colorStudio(coreimage::sampler src, coreimage::sampler guide, coreimage::sampler lut,
                                      float4 info, float4 master, float4 use) {
        float4 p = src.sample(src.coord());
        float3 input = p.rgb;
        float3 lab = csToLab(input), glab = csToLab(guide.sample(guide.coord()).rgb);
        float l = lab.x, c = length(lab.yz), h = atan2(lab.z, lab.y) / 6.2831853;
        float gl = glab.x, gc = length(glab.yz), gh = atan2(glab.z, glab.y) / 6.2831853;
        if (h < 0.0) { h += 1.0; }
        if (gh < 0.0) { gh += 1.0; }
        float l0 = l, c0 = c;
        float dh = 0.0, ds = 0.0, dl = 0.0, dc = 0.0, dL = 0.0, shown = 0.0;
        int n = int(info.x + 0.5), showIndex = int(floor(info.y + 0.5));
        float grey = smoothstep(0.0, 0.03, gc);
        for (int k = 0; k < n; k++) {
            float x = float(k * 4) + 0.5;
            float4 a = csTex(lut, x, 11.5), b = csTex(lut, x + 1.0, 11.5);
            float4 cc = csTex(lut, x + 2.0, 11.5), d = csTex(lut, x + 3.0, 11.5);
            float off = csOffset(gh, a.x);
            float wh = 1.0 - smoothstep(a.y * 360.0, (a.y + a.z) * 360.0, abs(off) * 360.0);
            float fc = 0.05 * a.w + 0.005, fl = 0.15 * a.w + 0.005;
            float wc = smoothstep(b.x - fc, b.x + fc, gc) * (1.0 - smoothstep(b.y - fc, b.y + fc, gc));
            float wl = smoothstep(b.z - fl, b.z + fl, gl) * (1.0 - smoothstep(b.w - fl, b.w + fl, gl));
            float w = wh * wc * wl * grey;
            if (k == showIndex) { shown = w; }
            dh += w * (cc.x - cc.w * csOffset(h, a.x));
            ds += w * cc.y;
            dl += w * cc.z;
            dc += w * d.x * (d.z - c0);
            dL += w * d.y * (d.w - l0);
        }
        h += dh;
        c = max((c + dc) * max(1.0 + ds, 0.0), 0.0);
        l = (l + dL) * exp2(dl / 3.0);
        gh += dh;
        gc *= max(1.0 + ds, 0.0);
        gl *= exp2(dl / 3.0);
        if (use.x > 0.5) {
            float hx = (gh - floor(gh)) * 64.0 + 0.5;
            float lx = clamp(gl, 0.0, 1.0) * 64.0 + 0.5, sx = clamp(gc / \(Float(maxChroma)), 0.0, 1.0) * 64.0 + 0.5;
            float hh = csTex(lut, hx, 0.5).r, hs = csTex(lut, hx, 1.5).r, hl = csTex(lut, hx, 2.5).r;
            float ls = csTex(lut, lx, 3.5).r, ss = csTex(lut, sx, 4.5).r, sl = csTex(lut, sx, 5.5).r;
            float lf = exp2((hl + sl) * smoothstep(0.0, 0.06, gc) / 3.0);
            float cf = max(1.0 + hs, 0.0) * max(1.0 + ls, 0.0) * max(1.0 + ss, 0.0);
            h += hh / 6.0;
            gh += hh / 6.0;
            c *= cf;
            gc *= cf;
            l *= lf;
        }
        float an = h * 6.2831853;
        float a = c * cos(an), b = c * sin(an);
        if (use.y > 0.5) {
            float ring = clamp(gc / \(Float(ColorWarp.ringChroma)), 0.0, \(Float(ColorWarp.rings)));
            float4 o = csTex(lut, (gh - floor(gh)) * 12.0 + 0.5, 6.5 + ring);
            a += o.r;
            b += o.g;
            l *= exp2(o.b / 3.0);
        }
        float k = clamp(info.z, -1.0, 1.0);
        if (abs(k) > 0.001) {
            float sat = min(length(float2(a, b)) / 0.2, 1.5);
            l *= exp2(-k * sat * 0.6 / 3.0);
            a *= 1.0 + 0.3 * k;
            b *= 1.0 + 0.3 * k;
        }
        float3 lin = csFromLab(float3(l, a, b));
        float fl0 = min(min(input.r, min(input.g, input.b)), 0.0);
        float lo = min(lin.r, min(lin.g, lin.b)), y = dot(lin, float3(0.2126, 0.7152, 0.0722));
        if (lo < fl0) {
            if (y > fl0 + 1e-6) {
                lin = y + (lin - y) * ((y - fl0) / (y - lo));
            } else {
                lin = max(lin, float3(fl0));
            }
        }
        if (use.z > 0.5) {
            float3 e = float3(csEncode(lin.r), csEncode(lin.g), csEncode(lin.b)) + master.rgb + master.a;
            lin = float3(csDecode(e.r), csDecode(e.g), csDecode(e.b));
        }
        if (showIndex >= 0) {
            float3 gr = float3(dot(input, float3(0.2126, 0.7152, 0.0722)) * 0.3);
            lin = gr + (lin - gr) * shown;
        }
        return float4(lin, p.a);
    }
    """
}
