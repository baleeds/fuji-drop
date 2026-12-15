import CoreImage
import Foundation
import simd

/// The colour mixer's eight colours, at their hues on the colour wheel (degrees: red 0, yellow 60,
/// green 120, …), as the angle round the grey axis of sRGB-encoded values (`ColorTools`).
public enum MixerColor: String, CaseIterable, Codable, Sendable, Identifiable {
    case red, orange, yellow, green, aqua, blue, purple, magenta

    public var id: String { rawValue }
    public var name: String { rawValue.capitalized }

    public var hue: Double {
        switch self {
        case .red: return 0
        case .orange: return 30
        case .yellow: return 60
        case .green: return 120
        case .aqua: return 180
        case .blue: return 240
        case .purple: return 270
        case .magenta: return 300
        }
    }

    /// The colours either side round the wheel (where its Hue slider turns it: − to `previous`).
    public var previous: MixerColor { Self.allCases[(index + Self.allCases.count - 1) % Self.allCases.count] }
    public var next: MixerColor { Self.allCases[(index + 1) % Self.allCases.count] }
    var index: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

/// The colour mixer: each of eight colours' Hue, Saturation and Luminance, −1…1 each. A pixel
/// between two of the colours takes a smooth mix of both's; greys are left alone.
public struct ColorMixer: Codable, Equatable, Sendable {
    public struct Channel: Codable, Equatable, Sendable {
        /// Turns the colour toward the next one round the wheel (positive, up to 30°) or the
        /// previous one.
        public var hue: Double = 0
        /// Toward grey (−1 is grey) or richer (+1 is twice the colour).
        public var saturation: Double = 0
        /// Darker or lighter: ±1 is about a stop, less on pale colours.
        public var luminance: Double = 0

        public init(hue: Double = 0, saturation: Double = 0, luminance: Double = 0) {
            (self.hue, self.saturation, self.luminance) = (hue, saturation, luminance)
        }

        public var isIdentity: Bool { abs(hue) <= 0.001 && abs(saturation) <= 0.001 && abs(luminance) <= 0.001 }

        private enum CodingKeys: String, CodingKey { case hue, saturation, luminance }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hue = try c.decodeIfPresent(Double.self, forKey: .hue) ?? 0
            saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 0
            luminance = try c.decodeIfPresent(Double.self, forKey: .luminance) ?? 0
        }
    }

    /// Only the colours that change, so a saved edit lists just those.
    private var channels: [MixerColor: Channel] = [:]

    public init() {}

    public subscript(color: MixerColor) -> Channel {
        get { channels[color] ?? Channel() }
        set { channels[color] = newValue.isIdentity ? nil : newValue }
    }

    public var isIdentity: Bool { channels.values.allSatisfy(\.isIdentity) }

    public init(from decoder: Decoder) throws {
        // A colour a later app adds is dropped (that app saves a later version, which this one
        // doesn't open).
        let all = try decoder.singleValueContainer().decode([String: Channel].self)
        for (key, channel) in all {
            if let color = MixerColor(rawValue: key) { self[color] = channel }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(Dictionary(uniqueKeysWithValues: channels.map { ($0.key.rawValue, $0.value) }))
    }
}

/// Colour grading: three colour wheels, a tint and a lift or fall for the shadows, the mid-tones
/// and the highlights, which overlap smoothly; Balance moves where they meet.
public struct ColorGrading: Codable, Equatable, Sendable {
    public struct Wheel: Codable, Equatable, Sendable {
        /// The tint's hue in degrees (0 red, 60 yellow, 120 green, 240 blue).
        public var hue: Double = 0
        /// How strong the tint is, 0…1 (the wheel's centre to its rim).
        public var saturation: Double = 0
        /// −1…1: darker or lighter, in this wheel's tones.
        public var luminance: Double = 0

        public init(hue: Double = 0, saturation: Double = 0, luminance: Double = 0) {
            (self.hue, self.saturation, self.luminance) = (hue, saturation, luminance)
        }

        public var isIdentity: Bool { saturation <= 0.001 && abs(luminance) <= 0.001 }
        /// The tint alone (the wheel's puck) is unset.
        public var hasTint: Bool { saturation > 0.001 }

        private enum CodingKeys: String, CodingKey { case hue, saturation, luminance }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hue = try c.decodeIfPresent(Double.self, forKey: .hue) ?? 0
            saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 0
            luminance = try c.decodeIfPresent(Double.self, forKey: .luminance) ?? 0
        }
    }

    public enum Range: String, CaseIterable, Sendable, Identifiable {
        case shadows, midtones, highlights
        public var id: String { rawValue }
        public var name: String { rawValue.capitalized }
    }

    public var shadows = Wheel()
    public var midtones = Wheel()
    public var highlights = Wheel()
    /// −1…1: the shadows reach higher (negative) or the highlights lower (positive).
    public var balance: Double = 0

    public init() {}

    public subscript(range: Range) -> Wheel {
        get {
            switch range {
            case .shadows: return shadows
            case .midtones: return midtones
            case .highlights: return highlights
            }
        }
        set {
            switch range {
            case .shadows: shadows = newValue
            case .midtones: midtones = newValue
            case .highlights: highlights = newValue
            }
        }
    }

    /// Nothing to render (Balance alone moves nothing).
    public var isNeutral: Bool { Range.allCases.allSatisfy { self[$0].isIdentity } }
    /// Nothing set at all: the edit stores none.
    public var isIdentity: Bool { isNeutral && abs(balance) <= 0.001 }

    /// Each wheel's tint and lift, and Balance, at `amount` (0…1) of their strength: a refined
    /// stock's at the photo's Intensity.
    public func faded(_ amount: Double) -> ColorGrading {
        let k = min(max(amount, 0), 1)
        var g = self
        for range in Range.allCases {
            g[range].saturation *= k
            g[range].luminance *= k
        }
        g.balance *= k
        return g
    }

    private enum CodingKeys: String, CodingKey { case shadows, midtones, highlights, balance }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        shadows = try c.decodeIfPresent(Wheel.self, forKey: .shadows) ?? Wheel()
        midtones = try c.decodeIfPresent(Wheel.self, forKey: .midtones) ?? Wheel()
        highlights = try c.decodeIfPresent(Wheel.self, forKey: .highlights) ?? Wheel()
        balance = try c.decodeIfPresent(Double.self, forKey: .balance) ?? 0
    }
}

/// The Color tool's mixer and wheels, in one pass of a Metal colour kernel on the finished picture
/// as sRGB-encoded values (extended: headroom over white and colours outside sRGB are kept, not
/// clipped as a 3D table would).
///
/// Hue is the angle round the grey axis (the hexcone's: red 0°, yellow 60°, …), and chroma the
/// value's distance from it. The mixer turns and scales the chroma about the grey axis (the mean of
/// the channels stays), and scales the whole value for Luminance; the wheels add a tint and a lift
/// weighted by tone (shadows (1 − L)², highlights L², mid-tones the rest).
enum ColorTools {
    /// How far a mixer colour's Hue at ±1 turns it, degrees.
    static let mixerHueRange = 30.0
    /// Encoded stops (a factor of 2^x on sRGB values, about 2.2x in light) at Luminance ±1.
    static let mixerLuminanceStops = 0.5
    /// A wheel's tint at its rim and its Luminance at ±1, in sRGB-encoded units.
    static let wheelTint = 0.2
    static let wheelLuminance = 0.2

    /// `mixer`: a mask's (the whole frame has only the wheels).
    static func apply(_ image: CIImage, mixer m: ColorMixer = ColorMixer(), grading g: ColorGrading) -> CIImage {
        let useMixer = !m.isIdentity, useGrading = !g.isNeutral
        guard useMixer || useGrading, let kernel = kernel else { return image }
        let e = image.extent
        guard let encoded = image.matchedFromWorkingSpace(to: SRGB.extended) else { return image }
        func vectors(_ value: (ColorMixer.Channel) -> Double) -> [CIVector] {
            let v = MixerColor.allCases.map { CGFloat(value(m[$0])) }
            return [CIVector(x: v[0], y: v[1], z: v[2], w: v[3]), CIVector(x: v[4], y: v[5], z: v[6], w: v[7])]
        }
        func tint(_ w: ColorGrading.Wheel) -> CIVector {
            let d = Self.tint(w)
            return CIVector(x: d.x, y: d.y, z: d.z)
        }
        let lifts = CIVector(x: g.shadows.luminance * wheelLuminance, y: g.midtones.luminance * wheelLuminance,
                             z: g.highlights.luminance * wheelLuminance)
        let arguments: [Any] = [encoded] + vectors(\.hue) + vectors(\.saturation) + vectors(\.luminance) + [
            CIVector(x: useMixer ? 1 : 0, y: useGrading ? 1 : 0),
            tint(g.shadows), tint(g.midtones), tint(g.highlights), lifts,
            pow(2, -min(max(g.balance, -1), 1)),
        ]
        guard let out = kernel.apply(extent: e, arguments: arguments) else { return image }
        return out.matchedToWorkingSpace(from: SRGB.extended)?.cropped(to: e) ?? image
    }

    /// A wheel's tint: toward its hue, as far as its saturation, in sRGB-encoded units.
    static func tint(_ w: ColorGrading.Wheel) -> SIMD3<Double> {
        hueDirection(w.hue) * wheelTint * min(max(w.saturation, 0), 1)
    }

    /// The mixer colours' hues round the wheel, and 360 to close it.
    static let centres = MixerColor.allCases.map(\.hue) + [360]

    /// The zero-mean RGB step that moves a value toward `degrees` on the wheel, one unit of the
    /// hexcone's chroma.
    static func hueDirection(_ degrees: Double) -> SIMD3<Double> {
        let a = degrees * .pi / 180, third = 2 * Double.pi / 3
        return SIMD3(cos(a), cos(a - third), cos(a + third)) * (2.0 / 3)
    }

    /// The same as the kernel, one value at a time (sRGB-encoded), for tests and the UI's swatches.
    static func reference(_ c: SIMD3<Double>, mixer: ColorMixer = ColorMixer(), grading: ColorGrading = ColorGrading()) -> SIMD3<Double> {
        var c = c
        if !mixer.isIdentity {
            let x = c.x - 0.5 * (c.y + c.z), y = 0.8660254 * (c.y - c.z)
            if hypot(x, y) > 1e-5 {
                var h = atan2(y, x) * 180 / .pi
                if h < 0 { h += 360 }
                let i = (0..<8).last { h >= centres[$0] } ?? 0
                var t = (h - centres[i]) / (centres[i + 1] - centres[i])
                t = t * t * (3 - 2 * t)
                let a = mixer[MixerColor.allCases[i]], b = mixer[MixerColor.allCases[(i + 1) % 8]]
                let dh = a.hue + (b.hue - a.hue) * t, ds = a.saturation + (b.saturation - a.saturation) * t
                let dl = a.luminance + (b.luminance - a.luminance) * t
                let mean = (c.x + c.y + c.z) / 3
                var chroma = c - SIMD3(repeating: mean)
                let th = dh * mixerHueRange * .pi / 180
                let u = SIMD3<Double>(repeating: 1 / 3.0.squareRoot())
                chroma = chroma * cos(th) + simd_cross(u, chroma) * sin(th)
                chroma *= max(1 + ds, 0)
                let hi = c.max(), lo = c.min()
                let s = hi > 1e-4 ? (hi - lo) / hi : 0
                let w = smoothstep(s, 0.05, 0.5)
                c = (SIMD3(repeating: mean) + chroma) * pow(2, dl * mixerLuminanceStops * w)
            }
        }
        if !grading.isNeutral {
            var l = min(max(SRGB.luma(c.x, c.y, c.z), 0), 1)
            l = pow(l, pow(2, -min(max(grading.balance, -1), 1)))
            let ws = (1 - l) * (1 - l), wh = l * l, wm = 1 - ws - wh
            func offset(_ w: ColorGrading.Wheel) -> SIMD3<Double> { tint(w) + SIMD3(repeating: w.luminance * wheelLuminance) }
            c += ws * offset(grading.shadows) + wm * offset(grading.midtones) + wh * offset(grading.highlights)
        }
        return c
    }

    private static let kernel: CIColorKernel? = MetalKernels.colorKernels(source, label: "Color tools")["colorTools"]

    static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    constant float centres[9] = { \(centres.map { "\(Float($0))" }.joined(separator: ", ")) };

    [[stitchable]] float4 colorTools(coreimage::sample_t p,
                                     float4 hueA, float4 hueB, float4 satA, float4 satB, float4 lumA, float4 lumB,
                                     float2 enabled, float3 shadows, float3 midtones, float3 highlights,
                                     float3 lifts, float balance) {
        float3 c = p.rgb;
        if (enabled.x > 0.5) {
            float x = c.r - 0.5 * (c.g + c.b), y = 0.8660254 * (c.g - c.b);
            if (length(float2(x, y)) > 1e-5) {
                float h = atan2(y, x) * 57.29578;
                if (h < 0.0) { h += 360.0; }
                float hues[8] = { hueA.x, hueA.y, hueA.z, hueA.w, hueB.x, hueB.y, hueB.z, hueB.w };
                float sats[8] = { satA.x, satA.y, satA.z, satA.w, satB.x, satB.y, satB.z, satB.w };
                float lums[8] = { lumA.x, lumA.y, lumA.z, lumA.w, lumB.x, lumB.y, lumB.z, lumB.w };
                int i = 0;
                for (int k = 1; k < 8; k++) { if (h >= centres[k]) { i = k; } }
                int j = (i + 1) % 8;
                float t = (h - centres[i]) / (centres[i + 1] - centres[i]);
                t = t * t * (3.0 - 2.0 * t);
                float dh = mix(hues[i], hues[j], t), ds = mix(sats[i], sats[j], t), dl = mix(lums[i], lums[j], t);
                float mean = (c.r + c.g + c.b) / 3.0;
                float3 chroma = c - mean;
                float th = dh * \(Float(mixerHueRange)) * 0.017453293;
                float3 u = float3(0.57735027);
                chroma = chroma * cos(th) + cross(u, chroma) * sin(th);
                chroma *= max(1.0 + ds, 0.0);
                float hi = max(c.r, max(c.g, c.b)), lo = min(c.r, min(c.g, c.b));
                float s = hi > 1e-4 ? (hi - lo) / hi : 0.0;
                float w = smoothstep(0.05, 0.5, s);
                c = (mean + chroma) * exp2(dl * \(Float(mixerLuminanceStops)) * w);
            }
        }
        if (enabled.y > 0.5) {
            float l = pow(clamp(dot(c, float3(0.2126, 0.7152, 0.0722)), 0.0, 1.0), balance);
            float ws = (1.0 - l) * (1.0 - l), wh = l * l, wm = 1.0 - ws - wh;
            c += ws * (shadows + lifts.x) + wm * (midtones + lifts.y) + wh * (highlights + lifts.z);
        }
        return float4(c, p.a);
    }
    """
}
