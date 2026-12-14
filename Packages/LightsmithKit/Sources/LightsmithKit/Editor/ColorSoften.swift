import CoreImage
import Foundation

/// Soften (the Color tool's Basic page): the most saturated colours eased in before the film stock,
/// on the scene's linear light, with ACES Reference Gamut Compression's curve, its knee softened.
///
/// A colour's distance is how far each channel is below the brightest, as a share of it:
/// `(max − c) / max`, the largest of the three. 0 is grey, 1 sRGB's edge (a channel at zero), more
/// a colour outside sRGB (a channel below zero). Distances below the threshold are left alone;
/// above it they're compressed so the limit lands on the edge, `power` setting the knee (ACES's
/// 1.2 is sharper: it barely moves a colour just above the threshold). The curve raises the weak
/// channels under a fixed brightest one, which lightens what it softens (a red like DSCF2826's
/// leash +0.3 stop at 100), so each softened colour is then scaled back to its own luminance: it
/// keeps its brightness and roughly its hue, and only loses saturation. Through a stock it comes
/// out slightly darker than before (the leash L* −1.2 at 50 and 100), which the owner liked; a
/// further darkening by how much was taken off (2 stops per unit) was too heavy on colours
/// outside sRGB and was dropped (Dec 14). Colours under the threshold are untouched, exactly.
///
/// One slider moves both ends: threshold 1 − 0.45·amount, limit 1 + amount. The owner liked ACES's
/// own curve (0.8 → 1.2, power 1.2) on the before/after sheet (Dec 14), where it took the edge off
/// a pool and snow-tubing gear, then asked for more at 50 and a good bit more at 100: at 0.5 (new
/// edits' start) this is 0.78 → 1.5, at 1, 0.55 → 2. DSCF2826's skin measured at most 0.57 (99 %
/// under 0.49), its red leash 0.86 (median), so the threshold stops above the skin. Measured first:
/// out-of-sRGB light at the stock's input is rare and only slightly out (`GamutProbeTests`), so
/// this is a look, not a fix for clipping.
///
/// Linear sRGB (extended), whatever the working space: the distances are sRGB's.
enum ColorSoften {
    /// The curve's knee (ACES's is 1.2).
    static let power = 1.0
    /// How far the threshold comes down, and the limit goes out, per unit of the slider.
    static let thresholdReach = 0.45
    static let limitReach = 1.0

    /// Where compression starts and the distance that lands on sRGB's edge, for `amount` (0…1).
    static func curve(_ amount: Double) -> (threshold: Double, limit: Double) {
        let a = min(max(amount, 0), 1)
        return (1 - thresholdReach * a, 1 + limitReach * a)
    }

    /// ACES's scale for the curve: the factor that puts `limit` on 1.
    static func scale(threshold t: Double, limit l: Double) -> Double {
        (l - t) / pow(pow((1 - t) / (l - t), -power) - 1, 1 / power)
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
            return m - (t + s * x / pow(1 + pow(x, power), 1 / power)) * m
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
        float3 dc = threshold + scale * x / pow(1.0 + pow(x, \(Float(power))), \(Float(1 / power)));
        float3 soft = select(c, m - dc * m, d > threshold);
        float3 w = float3(0.2126, 0.7152, 0.0722);
        float before = dot(c, w), after = dot(soft, w);
        return float4(before > 1e-6 && after > 1e-6 ? soft * (before / after) : soft, p.a);
    }
    """
}
