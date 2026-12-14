import CoreImage
import Foundation

/// Soften (the Color tool's Basic page): the most saturated colours eased in before the film stock,
/// on the scene's linear light (linear sRGB, whatever the working space).
///
/// A colour's distance is how far each channel is below the brightest, as a share of it (`distance`):
/// 0 is grey, 1 sRGB's edge, more a colour outside sRGB. Each channel's distance above the threshold
/// is compressed with ACES Reference Gamut Compression's curve, its knee softened to power 1 (ACES's
/// 1.2 barely moves a colour just above the threshold), so the limit lands on the edge. That raises
/// the weak channels under the brightest, which lightens the colour, so it is then scaled back to its
/// own luminance: it only loses saturation. Colours under the threshold are untouched.
///
/// The slider moves both ends: threshold 1 − 0.45·amount, limit 1 + amount (new edits start at 0.5:
/// 0.775 → 1.5). The threshold stops above skin (DSCF2826's at most 0.57; its red leash 0.86).
/// `GamutProbeTests` holds the measurements and sheets the curve was picked from (Dec 14).
enum ColorSoften {
    /// Where compression starts and the distance that lands on sRGB's edge, for `amount` (0…1).
    static func curve(_ amount: Double) -> (threshold: Double, limit: Double) {
        let a = min(max(amount, 0), 1)
        return (1 - 0.45 * a, 1 + a)
    }

    /// The curve's scale, which puts `limit` on 1: ACES's with power 1. Needs limit > 1 (amount > 0).
    static func scale(threshold t: Double, limit l: Double) -> Double {
        (l - t) * (1 - t) / (l - 1)
    }

    /// The largest of a colour's three distances from its brightest channel.
    static func distance<T: BinaryFloatingPoint & SIMDScalar>(_ c: SIMD3<T>) -> T {
        let m = c.max()
        return ((SIMD3(repeating: m) - c) / m).max()
    }

    static func apply(_ light: CIImage, amount: Double) -> CIImage {
        guard amount > 0.001, let kernel else { return light }
        let e = light.extent
        guard let linear = light.matchedFromWorkingSpace(to: EditRenderer.linearSRGB) else { return light }
        let (t, l) = curve(amount)
        guard let out = kernel.apply(extent: e, arguments: [linear, Float(t), Float(scale(threshold: t, limit: l))]) else { return light }
        return out.matchedToWorkingSpace(from: EditRenderer.linearSRGB)?.cropped(to: e) ?? light
    }

    /// The same as the kernel, one linear sRGB value at a time, for tests.
    static func reference(_ c: SIMD3<Double>, amount: Double) -> SIMD3<Double> {
        guard amount > 0.001 else { return c }
        let m = c.max()
        guard m > 1e-6 else { return c }
        let (t, l) = curve(amount), s = scale(threshold: t, limit: l)
        func one(_ v: Double) -> Double {
            let d = (m - v) / m
            guard d > t else { return v }
            let x = (d - t) / s
            return m - (t + s * x / (1 + x)) * m
        }
        let soft = SIMD3(one(c.x), one(c.y), one(c.z))
        let before = SRGB.luma(c.x, c.y, c.z), after = SRGB.luma(soft.x, soft.y, soft.z)
        // A colour far outside sRGB can have no luminance to keep (negative): it stays as softened.
        return before > 1e-6 && after > 1e-6 ? soft * (before / after) : soft
    }

    private static let kernel: CIColorKernel? = MetalKernels.colorKernels(source, label: "Soften")["colorSoften"]

    static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    [[stitchable]] float4 colorSoften(coreimage::sample_t p, float threshold, float scale) {
        float3 c = p.rgb;
        float m = max(c.r, max(c.g, c.b));
        if (m <= 1e-6) { return p; }
        float3 d = (m - c) / m;
        float3 x = max(d - threshold, 0.0) / scale;
        float3 soft = select(c, m - (threshold + scale * x / (1.0 + x)) * m, d > threshold);
        float3 w = float3(0.2126, 0.7152, 0.0722); // SRGB.luma's
        float before = dot(c, w), after = dot(soft, w);
        return float4(before > 1e-6 && after > 1e-6 ? soft * (before / after) : soft, p.a);
    }
    """
}
