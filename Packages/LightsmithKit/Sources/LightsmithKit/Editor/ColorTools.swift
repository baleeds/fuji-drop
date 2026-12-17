import CoreImage
import Foundation
import simd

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

/// The colour wheels, in one pass of a Metal colour kernel on the finished picture as sRGB-encoded
/// values (extended: headroom over white and colours outside sRGB are kept, not clipped as a 3D
/// table would): a tint and a lift weighted by tone (shadows (1 − L)², highlights L², mid-tones
/// the rest), the whole frame's and each mask's. (The mixer it once had was dropped, version 30
/// for the frame and 32 for masks.)
enum ColorTools {
    /// A wheel's tint at its rim and its Luminance at ±1, in sRGB-encoded units.
    static let wheelTint = 0.2
    static let wheelLuminance = 0.2

    static func apply(_ image: CIImage, grading g: ColorGrading) -> CIImage {
        guard !g.isNeutral, let kernel = kernel else { return image }
        let e = image.extent
        guard let encoded = image.matchedFromWorkingSpace(to: SRGB.extended) else { return image }
        func tint(_ w: ColorGrading.Wheel) -> CIVector {
            let d = Self.tint(w)
            return CIVector(x: d.x, y: d.y, z: d.z)
        }
        let lifts = CIVector(x: g.shadows.luminance * wheelLuminance, y: g.midtones.luminance * wheelLuminance,
                             z: g.highlights.luminance * wheelLuminance)
        let arguments: [Any] = [encoded, tint(g.shadows), tint(g.midtones), tint(g.highlights), lifts,
                                pow(2, -min(max(g.balance, -1), 1))]
        guard let out = kernel.apply(extent: e, arguments: arguments) else { return image }
        return out.matchedToWorkingSpace(from: SRGB.extended)?.cropped(to: e) ?? image
    }

    /// A wheel's tint: toward its hue, as far as its saturation, in sRGB-encoded units.
    static func tint(_ w: ColorGrading.Wheel) -> SIMD3<Double> {
        hueDirection(w.hue) * wheelTint * min(max(w.saturation, 0), 1)
    }

    /// The zero-mean RGB step that moves a value toward `degrees` on the wheel, one unit of the
    /// hexcone's chroma.
    static func hueDirection(_ degrees: Double) -> SIMD3<Double> {
        let a = degrees * .pi / 180, third = 2 * Double.pi / 3
        return SIMD3(cos(a), cos(a - third), cos(a + third)) * (2.0 / 3)
    }

    /// The same as the kernel, one value at a time (sRGB-encoded), for tests.
    static func reference(_ c: SIMD3<Double>, grading: ColorGrading = ColorGrading()) -> SIMD3<Double> {
        guard !grading.isNeutral else { return c }
        var l = min(max(SRGB.luma(c.x, c.y, c.z), 0), 1)
        l = pow(l, pow(2, -min(max(grading.balance, -1), 1)))
        let ws = (1 - l) * (1 - l), wh = l * l, wm = 1 - ws - wh
        func offset(_ w: ColorGrading.Wheel) -> SIMD3<Double> { tint(w) + SIMD3(repeating: w.luminance * wheelLuminance) }
        return c + ws * offset(grading.shadows) + wm * offset(grading.midtones) + wh * offset(grading.highlights)
    }

    private static let kernel: CIColorKernel? = MetalKernels.colorKernels(source, label: "Color tools")["colorTools"]

    static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    [[stitchable]] float4 colorTools(coreimage::sample_t p, float3 shadows, float3 midtones, float3 highlights,
                                     float3 lifts, float balance) {
        float3 c = p.rgb;
        float l = pow(clamp(dot(c, float3(0.2126, 0.7152, 0.0722)), 0.0, 1.0), balance);
        float ws = (1.0 - l) * (1.0 - l), wh = l * l, wm = 1.0 - ws - wh;
        c += ws * (shadows + lifts.x) + wm * (midtones + lifts.y) + wh * (highlights + lifts.z);
        return float4(c, p.a);
    }
    """
}
