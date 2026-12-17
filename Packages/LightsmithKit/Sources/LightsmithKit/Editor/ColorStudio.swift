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
    /// Half the full-strength core, degrees (`widthLimits`).
    public var width: Double = ColorRange.defaultWidth
    /// How far beyond the core it fades to nothing, degrees (`falloffLimits`).
    public var falloff: Double = ColorRange.defaultFalloff
    public static let widthLimits: ClosedRange<Double> = 0...90
    public static let falloffLimits: ClosedRange<Double> = 2...120
    public static let defaultWidth = 15.0
    public static let defaultFalloff = 25.0
    /// A hue in 0..<360.
    public static func wrapped(hue h: Double) -> Double { h - 360 * floor(h / 360) }

    // The Saturation and Lightness From / To sliders (both apps): their spans, and their values as
    // shown, out of 100, "Any" at the end that doesn't limit.
    public static let chromaLowLimits: ClosedRange<Double> = 0...0.3
    public static let chromaHighLimits: ClosedRange<Double> = 0.02...ColorStudio.maxChroma
    public static func chromaLabel(_ c: Double, unlimited: Bool) -> String {
        unlimited ? "Any" : "\(Int((c / ColorStudio.maxChroma * 100).rounded()))"
    }
    public static func lightLabel(_ l: Double, unlimited: Bool) -> String { unlimited ? "Any" : "\(Int((l * 100).rounded()))" }
    /// The bands' ends that limit: a short note for each ("saturation 30+", "lightness 20–80"),
    /// none when the range takes every saturation and lightness.
    public var bandNotes: [String] {
        let maxC = ColorStudio.maxChroma
        func note(_ name: String, _ low: Double, _ high: Double, lowFree: Bool, highFree: Bool, label: (Double, Bool) -> String) -> String? {
            switch (lowFree, highFree) {
            case (true, true): return nil
            case (false, true): return "\(name) \(label(low, false))+"
            case (true, false): return "\(name) up to \(label(high, false))"
            case (false, false): return "\(name) \(label(low, false))–\(label(high, false))"
            }
        }
        return [note("saturation", chromaLow, chromaHigh, lowFree: chromaLow <= 1e-4, highFree: chromaHigh >= maxC - 1e-4,
                     label: ColorRange.chromaLabel),
                note("lightness", lightLow, lightHigh, lowFree: lightLow <= 1e-4, highFree: lightHigh >= 1 - 1e-4,
                     label: ColorRange.lightLabel)].compactMap { $0 }
    }

    /// A copy to change apart: a new id, "<name> Copy".
    public var duplicated: ColorRange {
        var copy = self
        copy.id = UUID()
        copy.name += " Copy"
        return copy
    }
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
    /// What Hue at ±1 turns a range by, degrees (Hue vs Hue's curve turns by twice it).
    public static let rangeHueDegrees = 30.0

    /// A short name for a picked colour, by its Oklab hue (degrees).
    public static func name(hue h: Double) -> String {
        let names: [(Double, String)] = [(15, "Magenta"), (45, "Red"), (75, "Orange"), (100, "Yellow"), (125, "Lime"),
                                         (165, "Green"), (220, "Aqua"), (250, "Sky"), (285, "Blue"), (330, "Purple"), (360, "Magenta")]
        return names.first { h < $0.0 }?.1 ?? "Picked"
    }
    /// Turns the range round the wheel, ±1 is ±`rangeHueDegrees`.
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

    private enum CodingKeys: String, CodingKey {
        case id, name, isEnabled, hue, width, falloff, chromaLow, chromaHigh, lightLow, lightHigh, softness
        case hueShift, saturation, lightness, hueUniformity, saturationUniformity, lightnessUniformity
        case targetChroma, targetLightness
    }

    /// Safe to read whatever another app wrote: a field missing or unreadable takes its default,
    /// each value is held to its range, and only a range without a hue fails (`LossyRanges`
    /// leaves it out).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value(_ key: CodingKeys, _ fallback: Double, _ range: ClosedRange<Double>) -> Double {
            guard let v = try? c.decodeIfPresent(Double.self, forKey: key), v.isFinite else { return fallback }
            return min(max(v, range.lowerBound), range.upperBound)
        }
        guard let hue = try? c.decode(Double.self, forKey: .hue), hue.isFinite else {
            throw DecodingError.dataCorruptedError(forKey: .hue, in: c, debugDescription: "A colour range needs a hue")
        }
        self.init(name: (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "Range",
                  hue: ColorRange.wrapped(hue: hue))
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        isEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? true
        // Each falls back to its default, which `init(name:hue:)` has just set.
        width = value(.width, width, ColorRange.widthLimits)
        falloff = value(.falloff, falloff, ColorRange.falloffLimits)
        chromaLow = value(.chromaLow, chromaLow, 0...ColorStudio.maxChroma)
        chromaHigh = value(.chromaHigh, chromaHigh, 0...ColorStudio.maxChroma)
        lightLow = value(.lightLow, lightLow, 0...1)
        lightHigh = value(.lightHigh, lightHigh, 0...1)
        softness = value(.softness, softness, 0...1)
        hueShift = value(.hueShift, hueShift, -1...1)
        saturation = value(.saturation, saturation, -1...1)
        lightness = value(.lightness, lightness, -1...1)
        hueUniformity = value(.hueUniformity, hueUniformity, 0...1)
        saturationUniformity = value(.saturationUniformity, saturationUniformity, 0...1)
        lightnessUniformity = value(.lightnessUniformity, lightnessUniformity, 0...1)
        targetChroma = value(.targetChroma, targetChroma, 0...ColorStudio.maxChroma)
        targetLightness = value(.targetLightness, targetLightness, 0...1)
    }

    /// Changes no colour.
    public var isNeutral: Bool {
        [hueShift, saturation, lightness, hueUniformity, saturationUniformity, lightnessUniformity]
            .allSatisfy { abs($0) <= 0.001 } || !isEnabled
    }

    /// A range round a colour picked in the photo (sRGB-encoded): a narrow slice at its hue, its
    /// chroma well inside the band.
    /// A range round a colour picked from the photo (linear sRGB), named by its hue; nil when
    /// it's nearly grey (its hue is noise).
    public static func picked(linear: SIMD3<Double>) -> ColorRange? {
        let p = Oklab.lch(linear: linear)
        guard p.c > 0.012 else { return nil }
        return picked(SRGB.encode(linear), name: name(hue: p.h))
    }

    public static func picked(_ encoded: SIMD3<Double>, name: String = "Picked") -> ColorRange {
        let p = Oklab.lch(encoded: encoded)
        var r = ColorRange(name: name, hue: p.h)
        // As wide as an added range: on the phone's hue strip its marks are a finger apart.
        (r.width, r.falloff) = (ColorRange.defaultWidth, ColorRange.defaultFalloff)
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

    private enum CodingKeys: String, CodingKey { case points }

    /// Points that can't be read are left out; the rest are held to 0…1 across, −1…1 up.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let read = (try? c.decodeIfPresent(LossyArray<Point>.self, forKey: .points))?.elements ?? []
        self.init(points: read.filter { $0.x.isFinite && $0.y.isFinite }
            .map { Point(x: min(max($0.x, 0), 1), y: min(max($0.y, -1), 1)) })
    }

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

    /// Nodes that can't be read are left out.
    public init(from decoder: Decoder) throws {
        let all = (try? decoder.singleValueContainer().decode([String: LossyValue<[Double]>].self)) ?? [:]
        for (key, read) in all {
            guard let v = read.value else { continue }
            let parts = key.split(separator: ",").compactMap { Int($0) }
            guard parts.count == 2, v.count == 3, v.allSatisfy(\.isFinite), (1...Self.rings).contains(parts[1]) else { continue }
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

    /// What it adjusts, in words, for a line under a refined stock ("3 ranges", "curves", "warp",
    /// "Density", "Offset"): empty when it changes no colour.
    public var parts: [String] {
        let ranges = activeRanges.filter { !$0.isNeutral }.count
        var p: [String] = []
        if ranges > 0 { p.append(ranges == 1 ? "1 range" : "\(ranges) ranges") }
        if usesCurves { p.append("curves") }
        if !warp.isIdentity { p.append("warp") }
        if abs(density) > 0.001 { p.append("Density") }
        if !master.isIdentity { p.append("Offset") }
        return p
    }

    /// What a photo's own edit keeps (`EditSettings.colorStudio`): its ranges, Density and Offset,
    /// without curves or the warp mesh (those are the Refinery's, for stocks).
    public var forPhoto: ColorStudio {
        var s = self
        s.curveTable = [:]
        s.warp = ColorWarp()
        return s
    }

    /// What a mask keeps (`EditSettings.MaskAdjustments.colorStudio`, docs/PORTRAIT-PLAN.md): its
    /// ranges and Offset; no Density, curves or warp mesh.
    public var forMask: ColorStudio {
        var s = forPhoto
        s.density = 0
        return s
    }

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

    public var usesCurves: Bool { curveTable.values.contains { !$0.isFlat } }

    private enum CodingKeys: String, CodingKey { case ranges, curves, warp, density, master }

    /// Safe to read whatever another app wrote (docs/STOCK-REFINERY-PLAN.md, milestone 1): a part
    /// that can't be read is left out (a range, a curve, a warp node) or takes its default, and
    /// never stops the edit opening.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ranges = (try? c.decodeIfPresent(LossyArray<ColorRange>.self, forKey: .ranges))?.elements ?? []
        let curves = (try? c.decodeIfPresent([String: LossyValue<ColorCurve>].self, forKey: .curves)) ?? [:]
        for (key, curve) in curves {
            guard let kind = ColorCurve.Kind(rawValue: key), let curve = curve.value else { continue }
            self[kind] = curve
        }
        warp = (try? c.decodeIfPresent(ColorWarp.self, forKey: .warp)) ?? ColorWarp()
        let d = (try? c.decodeIfPresent(Double.self, forKey: .density)) ?? 0
        density = d.isFinite ? min(max(d, -1), 1) : 0
        master = (try? c.decodeIfPresent(ColorGrading.Wheel.self, forKey: .master)) ?? ColorGrading.Wheel()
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

    /// The enabled range that takes a colour (linear sRGB) most, if one takes it over half.
    public func range(taking linear: SIMD3<Double>) -> ColorRange? {
        ranges.filter(\.isEnabled)
            .map { ($0, weight(of: $0, linear: linear)) }
            .filter { $0.1 > 0.5 }
            .max { $0.1 < $1.1 }?.0
    }

    /// A range by its id, to read or change.
    public subscript(range id: UUID) -> ColorRange? {
        get { ranges.first { $0.id == id } }
        set {
            guard let i = ranges.firstIndex(where: { $0.id == id }) else { return }
            if let newValue { ranges[i] = newValue } else { ranges.remove(at: i) }
        }
    }

    /// Adds a range; false when the editor holds `maxRanges` already.
    public mutating func append(_ range: ColorRange) -> Bool {
        guard ranges.count < Self.maxRanges else { return false }
        ranges.append(range)
        return true
    }

    /// Removes a range; the range to select after (the one that took its place, else the last).
    public mutating func removeRange(_ id: UUID) -> UUID? {
        guard let i = ranges.firstIndex(where: { $0.id == id }) else { return nil }
        ranges.remove(at: i)
        return ranges.indices.contains(i) ? ranges[i].id : ranges.last?.id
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
         SIMD4(r.hueShift * ColorRange.rangeHueDegrees / 360, r.saturation, r.lightness, r.hueUniformity),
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

    /// The kernel's table for a stock's settings and a photo's: the stock's `table` in rows
    /// 0–11, the photo's in rows 12–23 (from `tableHeight`).
    static func tableImage(stock: ColorStudio?, photo: ColorStudio?) -> CIImage {
        let w = Self.tableWidth
        let t = (stock?.table() ?? blankTable) + (photo?.table() ?? blankTable)
        // A bitmap's first row is the image's top: rows reversed, so row r sits at y = r + ½.
        let rows = (0..<(2 * tableHeight)).reversed().flatMap { t[($0 * w)..<($0 * w + w)] }
        let floats = rows.flatMap { [Float($0.x), Float($0.y), Float($0.z), Float($0.w)] }
        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: w * 16,
                       size: CGSize(width: w, height: 2 * tableHeight), format: .RGBAf, colorSpace: nil)
    }

    /// A half of the table that's not used.
    private static let blankTable = [SIMD4<Double>](repeating: .zero, count: tableWidth * tableHeight)

    /// The Offset wheel's tint and lift, sRGB-encoded, as the other wheels' (`ColorTools`).
    var masterOffset: SIMD4<Double> {
        let t = ColorTools.tint(master)
        return SIMD4(t.x, t.y, t.z, master.luminance * ColorTools.wheelLuminance)
    }

    /// The guide's blur, a fraction of the long edge (about 2 px on a preview, 9 on a whole X-T1 frame).
    static let guideBlur = 0.0015

    /// `image` through the editor; `image` unchanged when it does nothing.
    public func apply(_ image: CIImage) -> CIImage { Self.apply(image, stock: nil, photo: self) }

    /// `image` through a refined stock's settings (`stock`, faded toward none by `strength`,
    /// 0…1: its Intensity), then the photo's on top, in one pass (docs/STOCK-REFINERY-PLAN.md,
    /// "Stock and photo together"). The blurred copy that decides which colours each part takes
    /// is carried through the stock's half as the picture is, and read by the photo's.
    public static func apply(_ image: CIImage, stock: ColorStudio?, strength: Double = 1, photo: ColorStudio?) -> CIImage {
        let stock = stock.flatMap { $0.isNeutral || strength <= 0.001 ? nil : $0 }
        let photo = photo.flatMap { $0.isNeutral ? nil : $0 }
        guard stock != nil || photo != nil, let kernel = Self.kernel else { return image }
        let e = image.extent
        guard let linear = image.matchedFromWorkingSpace(to: EditRenderer.linearSRGB) else { return image }
        let table = tableImage(stock: stock, photo: photo), tableExtent = table.extent
        // Read through a light blur, as Resolve's qualifier is: a pale sky's hue jumps between
        // neighbouring 8-bit values, and a range's falloff would show each jump as a band.
        let guide = linear.clampedToExtent()
            .applyingGaussianBlur(sigma: max(1, Self.guideBlur * max(e.width, e.height))).cropped(to: e)
        var arguments: [Any] = [linear, guide, table]
        arguments += (stock ?? ColorStudio()).stageArguments(active: stock != nil)
        arguments += (photo ?? ColorStudio()).stageArguments(active: photo != nil)
        arguments.append(Float(min(max(strength, 0), 1)))
        guard let out = kernel.apply(extent: e, roiCallback: { i, r in i == 2 ? tableExtent : r }, arguments: arguments)
        else { return image }
        return out.matchedToWorkingSpace(from: EditRenderer.linearSRGB)?.cropped(to: e) ?? image
    }

    /// One half's info (ranges, the range shown, Density, active), Offset and which parts it uses.
    private func stageArguments(active: Bool) -> [CIVector] {
        let shown = showing.flatMap { id in activeRanges.firstIndex { $0.id == id } } ?? -1
        let info = CIVector(x: CGFloat(activeRanges.count), y: CGFloat(shown), z: CGFloat(min(max(density, -1), 1)),
                            w: active ? 1 : 0)
        let m = masterOffset
        let use = CIVector(x: usesCurves ? 1 : 0, y: warp.isIdentity ? 0 : 1, z: master.isIdentity ? 0 : 1, w: 0)
        return [info, CIVector(x: m.x, y: m.y, z: m.z, w: m.w), use]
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
        Self.reference(linear: input, guide: guide, stock: nil, photo: self)
    }

    /// `apply(_:stock:strength:photo:)`, one linear sRGB value at a time.
    public static func reference(linear input: SIMD3<Double>, guide: SIMD3<Double>? = nil, stock: ColorStudio?,
                                 strength: Double = 1, photo: ColorStudio?) -> SIMD3<Double> {
        var value = input, g = guide ?? input
        if let stock, !stock.isNeutral, strength > 0.001 {
            let k = min(max(strength, 0), 1)
            value += (stock.stage(value, guide: g) - value) * k
            // The guide only matters to the photo's half.
            if photo != nil { g += (stock.stage(g, guide: g) - g) * k }
        }
        if let photo, !photo.isNeutral { value = photo.stage(value, guide: g) }
        return value
    }

    /// One half of the kernel (`csStage`).
    func stage(_ input: SIMD3<Double>, guide: SIMD3<Double>) -> SIMD3<Double> {
        let t = table()
        var (l, c, h) = Self.lct(input)
        // What decides how much each part takes: the guide, moved along with the value.
        var (gl, gc, gh) = Self.lct(guide)
        let (l0, c0) = (l, c)
        var dh = 0.0, ds = 0.0, dl = 0.0, dc = 0.0, dL = 0.0, shown = 0.0
        let showIndex = showing.flatMap { id in activeRanges.firstIndex { $0.id == id } } ?? -1
        for (k, r) in activeRanges.enumerated() {
            let p = packed(r)
            let w = Self.weight(p, l: gl, c: gc, h: gh * 360)
            if k == showIndex { shown = w }
            dh += w * (p[2].x - p[2].w * Self.hueOffset(h, p[0].x))
            ds += w * p[2].y
            // Lightness fades out over a wider band of chroma than the rest: in near-greys a
            // pixel's hue is noise, and lightness that follows it shows as blotches.
            let lightGrey = smoothstep(gc, 0, 0.06) / max(smoothstep(gc, 0, 0.03), 1e-4)
            dl += w * lightGrey * p[2].z
            dc += w * p[3].x * (p[3].z - c0)
            // Only lightnesses near the picked colour's are evened: further off it's another
            // thing of the same hue (a brown table under a face), which isn't pulled.
            let near = 1 - smoothstep(abs(gl - p[3].w), 0.1, 0.25)
            dL += w * lightGrey * p[3].y * near * (p[3].w - l0)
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

    // One half of the editor: the stock's settings (table rows from `row` 0) or the photo's (12).
    float3 csStage(float3 input, float3 g, coreimage::sampler lut, float row, float4 info, float4 master, float4 use) {
        float3 lab = csToLab(input), glab = csToLab(g);
        float l = lab.x, c = length(lab.yz), h = atan2(lab.z, lab.y) / 6.2831853;
        float gl = glab.x, gc = length(glab.yz), gh = atan2(glab.z, glab.y) / 6.2831853;
        if (h < 0.0) { h += 1.0; }
        if (gh < 0.0) { gh += 1.0; }
        float l0 = l, c0 = c;
        float dh = 0.0, ds = 0.0, dl = 0.0, dc = 0.0, dL = 0.0, shown = 0.0;
        int n = int(info.x + 0.5), showIndex = int(floor(info.y + 0.5));
        float grey = smoothstep(0.0, 0.03, gc), lightGrey = smoothstep(0.0, 0.06, gc) / max(grey, 1e-4);
        for (int k = 0; k < n; k++) {
            float x = float(k * 4) + 0.5;
            float4 a = csTex(lut, x, row + 11.5), b = csTex(lut, x + 1.0, row + 11.5);
            float4 cc = csTex(lut, x + 2.0, row + 11.5), d = csTex(lut, x + 3.0, row + 11.5);
            float off = csOffset(gh, a.x);
            float wh = 1.0 - smoothstep(a.y * 360.0, (a.y + a.z) * 360.0, abs(off) * 360.0);
            float fc = 0.05 * a.w + 0.005, fl = 0.15 * a.w + 0.005;
            float wc = smoothstep(b.x - fc, b.x + fc, gc) * (1.0 - smoothstep(b.y - fc, b.y + fc, gc));
            float wl = smoothstep(b.z - fl, b.z + fl, gl) * (1.0 - smoothstep(b.w - fl, b.w + fl, gl));
            float w = wh * wc * wl * grey;
            if (k == showIndex) { shown = w; }
            dh += w * (cc.x - cc.w * csOffset(h, a.x));
            ds += w * cc.y;
            dl += w * lightGrey * cc.z;
            dc += w * d.x * (d.z - c0);
            dL += w * lightGrey * d.y * (1.0 - smoothstep(0.1, 0.25, abs(gl - d.w))) * (d.w - l0);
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
            float hh = csTex(lut, hx, row + 0.5).r, hs = csTex(lut, hx, row + 1.5).r, hl = csTex(lut, hx, row + 2.5).r;
            float ls = csTex(lut, lx, row + 3.5).r, ss = csTex(lut, sx, row + 4.5).r, sl = csTex(lut, sx, row + 5.5).r;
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
            float4 o = csTex(lut, (gh - floor(gh)) * 12.0 + 0.5, row + 6.5 + ring);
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
        return lin;
    }

    // The stock's settings faded in by `strength` (its guide moved along with it, when the
    // photo's half reads it), then the photo's.
    [[stitchable]] float4 colorStudio(coreimage::sampler src, coreimage::sampler guide, coreimage::sampler lut,
                                      float4 info0, float4 master0, float4 use0,
                                      float4 info1, float4 master1, float4 use1, float strength) {
        float4 p = src.sample(src.coord());
        float3 x = p.rgb, g = guide.sample(guide.coord()).rgb;
        if (info0.w > 0.5) {
            float3 moved = csStage(x, g, lut, 0.0, info0, master0, use0);
            if (info1.w > 0.5) { g = mix(g, csStage(g, g, lut, 0.0, info0, master0, use0), strength); }
            x = mix(x, moved, strength);
        }
        if (info1.w > 0.5) { x = csStage(x, g, lut, \(Float(tableHeight)), info1, master1, use1); }
        return float4(x, p.a);
    }
    """
}

// MARK: - Reading what can be read

/// An array whose elements that can't be decoded are left out.
struct LossyArray<Element: Decodable>: Decodable {
    var elements: [Element] = []

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        while !c.isAtEnd {
            if let element = try? c.decode(Element.self) {
                elements.append(element)
            } else {
                _ = try? c.decode(Skipped.self)
            }
        }
    }

    /// Anything, read past.
    private struct Skipped: Decodable { init(from decoder: Decoder) throws {} }
}

/// A value, or nil when it can't be decoded.
struct LossyValue<Value: Decodable>: Decodable {
    var value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

extension EditSettings {
    /// The picture the colour editor reads colours from (the droppers, the phone's hue strip): these settings
    /// without the colour editor, and without the effects that come after it (halation, grain,
    /// vignette), which it never sees.
    public var colourEditorInput: EditSettings {
        var s = self
        s.colorStudio = ColorStudio()
        s.halation = 0
        s.grain = 0
        s.vignette = 0
        return s
    }
}
