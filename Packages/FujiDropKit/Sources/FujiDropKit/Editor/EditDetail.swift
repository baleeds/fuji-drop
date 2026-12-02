import CoreImage
import Foundation

/// Detail by region (`docs/NOISE-PLAN.md`, "Revised plan: detail by region"): a mask's
/// Sharpening, Texture and Clarity are one operation at three sizes. The picture's luminance
/// minus a smoothed copy is its detail at that size; some of it is added back (positive) or
/// taken away (negative, softening toward the smoothed copy).
///
/// Texture and Clarity smooth with an edge-aware (self-guided) filter, so a strong edge (a
/// bright sky against a dark ridge) stays in the smoothed copy and isn't haloed; only detail
/// fainter than about √ε is moved. Sharpening is a plain unsharp mask at about a pixel: edges
/// are what it's for.
///
/// All on the sRGB-encoded picture (so it acts evenly from shadows to highlights), on
/// luminance only (no colour fringes), sizes as fractions of the long edge (the preview and the
/// save match). Positive Texture and Sharpening are held back on noisy frames (`noiseLimit`) so
/// grain isn't sharpened.
public enum DetailTuning {
    /// Window radius, fraction of the long edge (~12 px on a full X-T1 frame), and ε on encoded
    /// luminance: detail fainter than ~0.1 counts as texture, stronger as an edge.
    public static let textureRadius = 0.0025, textureEpsilon = 0.01
    /// Added detail per unit of slider; negative softens up to `soften` of the way to smooth.
    public static let textureGain = 1.2
    /// About 1 % of the long edge (the classic Clarity's radius), edges above ~0.12.
    public static let clarityRadius = 0.01, clarityEpsilon = 0.015
    public static let clarityGain = 1.0
    /// About a pixel on a full frame (Gaussian radius), no less than `sharpeningMinRadius` px.
    public static let sharpeningRadius = 0.00025, sharpeningMinRadius = 0.5
    public static let sharpeningGain = 1.5
    /// Negative sliders: how far toward the smoothed copy at −1.
    public static let soften = 0.7
    /// Negative Texture also evens out colour blotches (Dec 2: a sky's mottling is ~3× more
    /// colour than brightness, and Auto's saturation adds ~20 %): each pixel's colour moves
    /// toward its window's mean (radius `chromaRadius` of the long edge, ~25 px on a full frame),
    /// fully where they differ little, not at all past `chromaThreshold` (encoded RGB, about 4
    /// ΔE): blotches go, real colour detail and edges stay. The share is −Texture ×
    /// `chromaGain`, at most 1. Positive Texture leaves colour alone (it would lift colour noise).
    public static let chromaRadius = 0.005, chromaThreshold = 0.02, chromaGain = 2.5
    /// Positive Texture and Sharpening at full strength up to `cleanISO` (effective: ISO pushed
    /// by Exposure), falling in stops to `noisyShare` at `noisyISO`. First guesses: tune at 100 %
    /// on the owner's high-ISO frames.
    public static let cleanISO = 800.0, noisyISO = 6400.0, noisyShare = 0.2
    /// Face Enhance's Hair at full: strands defined (Texture, a little Sharpening), a little
    /// shine and body (Clarity), and richer colour (Saturation; grey hair has little to lift).
    /// Dec 2: scaled back for the subject's own detail, which reaches the hair too (Auto's
    /// portraits: subject 6/3/6 plus Hair 30 ≈ the 24/8/9 the owner liked from Hair alone).
    public static let hairTexture = 0.6, hairSharpening = 0.1, hairClarity = 0.15, hairSaturation = 0.15

    /// The share of positive Texture and Sharpening a frame shot at `iso` and brightened by
    /// `exposure` stops gets (1 if the ISO is unknown).
    public static func noiseLimit(iso: Double?, exposure: Double) -> Double {
        guard let iso, iso > 0 else { return 1 }
        let effective = iso * pow(2, max(exposure, 0))
        let t = min(max(log2(effective / cleanISO) / log2(noisyISO / cleanISO), 0), 1)
        return 1 - (1 - noisyShare) * t
    }
}

extension EditSettings.MaskAdjustments {
    /// This region's Texture, Clarity and Sharpening with `other`'s added (the whole frame's,
    /// under a mask's): the detail the region gets.
    func addingDetail(_ other: Self) -> Self {
        var a = self
        (a.texture, a.clarity, a.sharpening) = (texture + other.texture, clarity + other.clarity, sharpening + other.sharpening)
        return a
    }
}

extension EditRenderer {
    /// One picture's detail bands, built once and shared by every region that uses them.
    struct DetailBands {
        /// The picture, sRGB-encoded. Only the guided filters' coefficients are cached: cached, the
        /// picture and its slight Sharpening blur came back swapped (Core Image, Dec 2026).
        let encoded: CIImage
        let extent: CGRect
        /// Positive Texture and Sharpening's share on this frame (`DetailTuning.noiseLimit`).
        let noiseLimit: Double
        private let kernels: [String: CIColorKernel]
        private var texture: CIImage?
        private var clarity: CIImage?
        private var sharp: CIImage?
        /// The picture's window mean, for negative Texture's colour smoothing.
        private var colourMean: CIImage?

        /// Bands for the sizes `regions` use; nil if the kernels didn't compile.
        init?(_ picture: CIImage, using adjustments: [EditSettings.MaskAdjustments], noiseLimit: Double) {
            let e = picture.extent
            guard !e.isInfinite, e.width >= 2, e.height >= 2 else { return nil }
            kernels = Self.kernels
            guard kernels.count == 5 else { return nil }
            extent = e
            self.noiseLimit = noiseLimit
            encoded = picture.applyingFilter("CILinearToSRGBToneCurve").cropped(to: e)
            let long = Double(max(e.width, e.height))
            let t = DetailTuning.self
            if adjustments.contains(where: { abs($0.texture) > 0.001 }) {
                texture = guided(radius: long * t.textureRadius, epsilon: t.textureEpsilon)
            }
            if adjustments.contains(where: { $0.texture < -0.001 }) {
                let width = 2 * max(long * t.chromaRadius, 1.5).rounded() + 1
                colourMean = encoded.clampedToExtent().applyingFilter("CIBoxBlur", parameters: [kCIInputRadiusKey: width]).cropped(to: e)
            }
            if adjustments.contains(where: { abs($0.clarity) > 0.001 }) {
                clarity = guided(radius: long * t.clarityRadius, epsilon: t.clarityEpsilon)
            }
            if adjustments.contains(where: { abs($0.sharpening) > 0.001 }) {
                sharp = encoded.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [
                    kCIInputRadiusKey: max(long * t.sharpeningRadius, t.sharpeningMinRadius),
                ]).cropped(to: e)
            }
        }

        /// A self-guided filter's averaged coefficients (He, Sun & Tang). It runs on luminance
        /// less 0.5, so the squares stay small and the variance holds up in half floats.
        private func guided(radius: Double, epsilon: Double) -> CIImage? {
            // CIBoxBlur's "radius" is the box's width (2 or less: no blur).
            let width = 2 * max(radius, 1.5).rounded() + 1
            func box(_ image: CIImage) -> CIImage {
                image.clampedToExtent().applyingFilter("CIBoxBlur", parameters: [kCIInputRadiusKey: width]).cropped(to: extent)
            }
            guard let centred = kernels["dtCentre"]?.apply(extent: extent, arguments: [encoded]),
                  let coef = kernels["dtCoef"]?.apply(extent: extent, arguments: [box(centred), epsilon]) else { return nil }
            return box(coef).insertingIntermediate()
        }

        /// The picture (linear) with one region's detail sliders applied everywhere; the caller
        /// blends it in by the region's mask.
        func apply(_ a: EditSettings.MaskAdjustments, to picture: CIImage) -> CIImage {
            let t = DetailTuning.self
            func k(_ amount: Double, _ gain: Double, limited: Bool) -> Double {
                let x = min(max(amount, -1), 1)
                return x > 0 ? x * gain * (limited ? noiseLimit : 1) : x * t.soften
            }
            var out = picture.applyingFilter("CILinearToSRGBToneCurve")
            if let s = sharp, abs(a.sharpening) > 0.001 {
                out = add(out, plain: s, k(a.sharpening, t.sharpeningGain, limited: true))
            }
            if let b = texture, abs(a.texture) > 0.001 {
                out = add(out, band: b, k(a.texture, t.textureGain, limited: true))
            }
            if let mean = colourMean, a.texture < -0.001 {
                let share = min(-a.texture * t.chromaGain, 1)
                out = kernels["dtChroma"]?.apply(extent: extent, arguments: [out, encoded, mean, share, t.chromaThreshold]) ?? out
            }
            if let b = clarity, abs(a.clarity) > 0.001 {
                out = add(out, band: b, k(a.clarity, t.clarityGain, limited: false))
            }
            return out.applyingFilter("CISRGBToneCurveToLinear").cropped(to: extent)
        }

        private func add(_ image: CIImage, band coef: CIImage, _ k: Double) -> CIImage {
            kernels["dtGuided"]?.apply(extent: extent, arguments: [image, encoded, coef, k]) ?? image
        }

        private func add(_ image: CIImage, plain blur: CIImage, _ k: Double) -> CIImage {
            kernels["dtPlain"]?.apply(extent: extent, arguments: [image, encoded, blur, k]) ?? image
        }

        private static let kernels = MetalKernels.colorKernels(source, label: "Detail")

        private static let source = """
        #include <CoreImage/CoreImage.h>
        using namespace metal;

        static float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

        // Luminance less 0.5 (d), and d².
        [[stitchable]] float4 dtCentre(coreimage::sample_t px) {
            float d = luma(px.rgb) - 0.5;
            return float4(d, d * d, 0, 1);
        }
        // From window means of d and d²: a = var / (var + ε), b = mean(d)(1 − a).
        [[stitchable]] float4 dtCoef(coreimage::sample_t m, float eps) {
            float v = max(m.g - m.r * m.r, 0.0);
            float a = v / (v + eps);
            return float4(a, m.r * (1.0 - a), 0, 1);
        }
        // image + k × (d − smoothed d), d from the original picture.
        [[stitchable]] float4 dtGuided(coreimage::sample_t image, coreimage::sample_t px, coreimage::sample_t coef, float k) {
            float d = luma(px.rgb) - 0.5;
            float detail = d - (coef.r * d + coef.g);
            return float4(image.rgb + k * detail, image.a);
        }
        // Colour (less luminance) toward its window mean by `share`, where they differ by less
        // than `limit`: blotches even out, edges and real colour detail don't move.
        [[stitchable]] float4 dtChroma(coreimage::sample_t image, coreimage::sample_t px, coreimage::sample_t mean,
                                       float share, float limit) {
            float3 c = px.rgb - luma(px.rgb), m = mean.rgb - luma(mean.rgb), d = m - c;
            float w = clamp(1.0 - length(d) / limit, 0.0, 1.0);
            return float4(image.rgb + share * w * d, image.a);
        }
        // image + k × (luminance − its blur).
        [[stitchable]] float4 dtPlain(coreimage::sample_t image, coreimage::sample_t px, coreimage::sample_t blur, float k) {
            return float4(image.rgb + k * (luma(px.rgb) - luma(blur.rgb)), image.a);
        }
        """
    }
}
