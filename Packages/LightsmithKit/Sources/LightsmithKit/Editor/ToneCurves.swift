import CoreImage
import Foundation

/// A refined stock's tone curves (docs/STOCK-REFINERY-PLAN.md, milestone 4): Luma and the Red,
/// Green and Blue channels, on sRGB-encoded values. Each is a `ColorCurve` of offsets, as the
/// colour curves are: flat is no change, and a point's height moves its input up or down by up
/// to `reach` (half the range at the box's edge).
///
/// The channels go first, each on its own value; then Luma, on the Rec.709 luma of the result,
/// scales the colour by the change so its hue and saturation stay (Capture One's Luma curve),
/// never below black (a luma below 0 would flip the colour).
public struct ToneCurves: Codable, Equatable, Sendable {
    public enum Kind: String, CaseIterable, Codable, Identifiable, Sendable {
        case luma, red, green, blue
        public var id: String { rawValue }
        public var title: String { rawValue.capitalized }
    }

    /// How far a point at the box's edge (±1) moves its value: half the range.
    public static let reach = 0.5
    /// Samples across 0…1 in the kernel's table.
    static let samples = 65

    private var curves: [String: ColorCurve] = [:]

    public init() {}

    public subscript(kind: Kind) -> ColorCurve {
        get { curves[kind.rawValue] ?? ColorCurve() }
        set { curves[kind.rawValue] = newValue.points.isEmpty ? nil : newValue }
    }

    /// No curve bends anything.
    public var isIdentity: Bool { curves.values.allSatisfy(\.isFlat) }

    /// Unreadable curves (another app's) are left out, never stopping the version opening.
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let read = (try? c.decode([String: LossyValue<ColorCurve>].self)) ?? [:]
        for (key, curve) in read {
            guard let kind = Kind(rawValue: key), let curve = curve.value else { continue }
            self[kind] = curve
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(curves)
    }

    // MARK: Rendering

    /// The kernel's table: `samples` × 1 RGBA floats, (luma, red, green, blue) offsets. `film`'s
    /// Toe, Shoulder, Fade and White point go into the luma column ahead of the Luma curve, as
    /// offsets in the same units (exact at full strength).
    func table(film: FilmTone = FilmTone()) -> [SIMD4<Double>] {
        let s = Kind.allCases.map { self[$0].samples(Self.samples, periodic: false) }
        let curves = (0..<Self.samples).map { SIMD4(s[0][$0], s[1][$0], s[2][$0], s[3][$0]) }
        guard film.usesLuma else { return curves }
        return curves.indices.map { i in
            let y = Double(i) / Double(Self.samples - 1), toned = film.luma(y)
            var v = curves[i]
            v.x = (toned + Self.reach * Self.lerp(curves, at: toned).x - y) / Self.reach
            return v
        }
    }

    /// `image` through the curves at `strength` (a refined stock's at the photo's Intensity),
    /// with `film`'s luma part first; `image` itself when they do nothing.
    public func apply(_ image: CIImage, strength: Double = 1, film: FilmTone = FilmTone()) -> CIImage {
        let k = min(max(strength, 0), 1)
        guard !isIdentity || film.usesLuma, k > 0.001, let kernel = Self.kernel else { return image }
        let e = image.extent
        guard let encoded = image.matchedFromWorkingSpace(to: SRGB.extended) else { return image }
        let floats = table(film: film).flatMap { [Float($0.x), Float($0.y), Float($0.z), Float($0.w)] }
        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        let lut = CIImage(bitmapData: data, bytesPerRow: Self.samples * 16, size: CGSize(width: Self.samples, height: 1),
                          format: .RGBAf, colorSpace: nil)
        let lutExtent = lut.extent
        guard let out = kernel.apply(extent: e, roiCallback: { i, r in i == 1 ? lutExtent : r },
                                     arguments: [encoded, lut, Float(k * Self.reach)])
        else { return image }
        return out.matchedToWorkingSpace(from: SRGB.extended)?.cropped(to: e) ?? image
    }

    /// The kernel, one sRGB-encoded value at a time, for tests.
    public func reference(encoded input: SIMD3<Double>, strength: Double = 1, film: FilmTone = FilmTone()) -> SIMD3<Double> {
        let k = min(max(strength, 0), 1) * Self.reach
        guard !isIdentity || film.usesLuma, k > 0.001 * Self.reach else { return input }
        let t = table(film: film)
        func at(_ v: Double) -> SIMD4<Double> { Self.lerp(t, at: v) }
        var e = input + k * SIMD3(at(input.x).y, at(input.y).z, at(input.z).w)
        let y = SRGB.luma(e.x, e.y, e.z)
        let y2 = max(y + k * at(y).x, 0)
        e = y > 1e-4 ? e * (y2 / y) : e + SIMD3(repeating: y2 - y)
        return e
    }

    /// A `samples`-long table read at `v` (0…1, clamped), as the kernel's linear sampling does.
    private static func lerp(_ t: [SIMD4<Double>], at v: Double) -> SIMD4<Double> {
        let x = v.clamped(to: 0...1) * Double(samples - 1)
        let i = min(Int(x), samples - 2), f = x - Double(i)
        return t[i] * (1 - f) + t[i + 1] * f
    }

    private static let kernel: CIKernel? = MetalKernels.generalKernels(source, label: "Tone curves")["toneCurves"]

    static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    float4 tcAt(coreimage::sampler t, float v) {
        return t.sample(t.transform(float2(clamp(v, 0.0, 1.0) * 64.0 + 0.5, 0.5)));
    }

    [[stitchable]] float4 toneCurves(coreimage::sampler src, coreimage::sampler lut, float k) {
        float4 p = src.sample(src.coord());
        float3 e = p.rgb + k * float3(tcAt(lut, p.r).g, tcAt(lut, p.g).b, tcAt(lut, p.b).a);
        float y = dot(e, float3(0.2126, 0.7152, 0.0722));
        float y2 = max(y + k * tcAt(lut, y).r, 0.0);
        e = y > 1e-4 ? e * (y2 / y) : e + (y2 - y);
        return float4(e, p.a);
    }
    """
}
