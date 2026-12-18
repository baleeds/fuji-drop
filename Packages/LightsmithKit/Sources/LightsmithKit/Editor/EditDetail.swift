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
    /// Interactive renders (`EditRenderer.Quality`): Texture and Clarity's guided filters work
    /// out their coefficients at a reduced size, then enlarge them smoothly (fast guided filter,
    /// He & Sun 2015): the window radius, in reduced pixels, is at least this. About 3–4× faster
    /// at 4K on an iPhone 16 (docs/render-spike.md).
    static let guidedStep = 4.0
    /// Face Enhance's Hair at full: strands defined (Texture, a little Sharpening), a little
    /// shine and body (Clarity). Dec 2: scaled back for the subject's own detail, which reaches
    /// the hair too (Auto's portraits: subject 6/3/6 plus Hair 30 ≈ the 24/8/9 the owner liked
    /// from Hair alone).
    public static let hairTexture = 0.6, hairSharpening = 0.1, hairClarity = 0.15
    /// Hair Color at full: richer, not just more coloured (owner, Dec 17; it was Saturation 0.15
    /// alone, +9 %, too little to see). Saturation (`EditRenderer.colour`: +24 %; grey hair has
    /// little to lift) and its darker tones deepened, a power on linear light (1.12: a dark
    /// strand at 0.05 down half a stop, mid grey 0.3, blonde at 0.4 a sixth, white kept).
    public static let hairSaturation = 0.4, hairDeepen = 0.12
    /// The share of Hair's added detail that darkens (the gaps between strands, the hair's shaded
    /// side); what lightens (the strands, their shine) is kept in full. Owner, Dec 4: at the
    /// full share light hair went darker and muddier (DSCF0765 at Hair 100: a quarter of its
    /// darker hair down by more than 3, its light hair up).
    public static let hairDarkShare = 0.35

    /// The share of positive Texture and Sharpening a frame (its ISO, by its camera's
    /// `DetailNoise`) brightened by `exposure` stops gets; 1 if the ISO is unknown.
    public static func noiseLimit(_ noise: FrameNoise?, exposure: Double) -> Double {
        guard let noise, noise.iso > 0 else { return 1 }
        let points = noise.points
        let effective = noise.iso * pow(2, max(exposure, 0))
        let t = min(max(log2(effective / points.cleanISO) / log2(points.noisyISO / points.cleanISO), 0), 1)
        return 1 - (1 - points.noisyShare) * t
    }
}

extension EditSettings.MaskAdjustments {
    var usesTexture: Bool { abs(texture) > 0.001 }
    var usesClarity: Bool { abs(clarity) > 0.001 }
    var usesSharpening: Bool { abs(sharpening) > 0.001 }
    /// Negative Texture: also evens out colour blotches.
    var softensTexture: Bool { texture < -0.001 }

    /// Its Texture, Clarity and Sharpening alone.
    var detail: Self {
        get { Self(clarity: clarity, texture: texture, sharpening: sharpening) }
        set { (texture, clarity, sharpening) = (newValue.texture, newValue.clarity, newValue.sharpening) }
    }

    /// This region's Texture, Clarity and Sharpening with `other`'s added (the whole frame's,
    /// under a mask's): the detail the region gets.
    func addingDetail(_ other: Self) -> Self {
        var a = self
        a.detail = Self(clarity: clarity + other.clarity, texture: texture + other.texture, sharpening: sharpening + other.sharpening)
        return a
    }
}

/// Each pixel's Texture, Clarity and Sharpening: the whole frame's, and the masks' own added by
/// their masks (`DetailBands.adding`), for `DetailBands.apply(_: DetailAmounts)`.
struct DetailAmounts {
    var whole: EditSettings.MaskAdjustments
    /// The masks' own, summed (red Sharpening, green Texture, blue Clarity); nil with none.
    var masked: CIImage?
}

extension EditRenderer {
    /// One picture's detail bands, built once and shared by every region that uses them.
    struct DetailBands {
        /// The picture, sRGB-encoded, made once per render (every band and the final pass read it;
        /// otherwise the stock was computed twice). Not cached across renders: cached, the picture
        /// and its slight Sharpening blur came back swapped (Core Image, Dec 2026).
        let encoded: CIImage
        /// Positive Texture and Sharpening's share on this frame (`DetailTuning.noiseLimit`).
        let noiseLimit: Double
        private var texture: CIImage?
        private var clarity: CIImage?
        private var sharp: CIImage?
        /// The picture's window mean, for negative Texture's colour smoothing.
        private var colourMean: CIImage?
        var extent: CGRect { encoded.extent }

        /// Bands for the sizes `adjustments` use (`apply` takes only those); nil if the kernels
        /// didn't compile.
        init?(_ picture: CIImage, using adjustments: [EditSettings.MaskAdjustments], noiseLimit: Double) {
            let e = picture.extent
            guard !e.isInfinite, e.width >= 2, e.height >= 2, !Self.kernels.isEmpty else { return nil }
            self.noiseLimit = noiseLimit
            encoded = picture.applyingFilter("CILinearToSRGBToneCurve").cropped(to: e).insertingIntermediate(cache: false)
            let long = Double(max(e.width, e.height))
            let t = DetailTuning.self
            func uses(_ test: (EditSettings.MaskAdjustments) -> Bool) -> Bool { adjustments.contains(where: test) }
            // Luminance less 0.5, and its square: both guided filters' input.
            let centred = uses(\.usesTexture) || uses(\.usesClarity)
                ? Self.kernels["dtCentre"]?.apply(extent: e, arguments: [encoded]) : nil
            if uses(\.usesTexture) { texture = guided(centred, radius: long * t.textureRadius, epsilon: t.textureEpsilon) }
            if uses(\.usesClarity) { clarity = guided(centred, radius: long * t.clarityRadius, epsilon: t.clarityEpsilon) }
            if uses(\.softensTexture) { colourMean = box(encoded, radius: long * t.chromaRadius) }
            if uses(\.usesSharpening) {
                sharp = encoded.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [
                    kCIInputRadiusKey: max(long * t.sharpeningRadius, t.sharpeningMinRadius),
                ]).cropped(to: e)
            }
        }

        /// The window mean, `radius` either side. CIBoxBlur's "radius" is the box's width (2 or
        /// less: no blur).
        private func box(_ image: CIImage, radius: Double) -> CIImage {
            image.clampedToExtent().applyingFilter("CIBoxBlur", parameters: [kCIInputRadiusKey: 2 * max(radius, 1.5).rounded() + 1])
                .cropped(to: extent)
        }

        /// A self-guided filter's averaged coefficients (He, Sun & Tang), from `centred`: it runs
        /// on luminance less 0.5, so the squares stay small and the variance holds up in half floats.
        /// Interactive renders work it out at a reduced size (`DetailTuning.guidedStep`) and
        /// enlarge it smoothly (fast guided filter): the detail itself still comes from the
        /// full-size picture.
        private func guided(_ centred: CIImage?, radius: Double, epsilon: Double) -> CIImage? {
            guard let centred else { return nil }
            let step = EditRenderer.quality == .interactive ? max(1, (radius / DetailTuning.guidedStep).rounded(.down)) : 1
            guard step > 1 else {
                guard let coef = Self.kernels["dtCoef"]?.apply(extent: extent, arguments: [box(centred, radius: radius), epsilon])
                else { return nil }
                return box(coef, radius: radius).insertingIntermediate(cache: false)
            }
            // Reduced by averaging (Lanczos would ring on d²), coefficients there, then enlarged.
            let small = centred.clampedToExtent().applyingFilter("CIBoxBlur", parameters: [kCIInputRadiusKey: step])
                .samplingLinear().transformed(by: CGAffineTransform(scaleX: 1 / step, y: 1 / step))
            let smallExtent = CGRect(x: extent.minX / step, y: extent.minY / step,
                                     width: extent.width / step, height: extent.height / step).integral
            func smallBox(_ image: CIImage) -> CIImage {
                image.clampedToExtent().applyingFilter("CIBoxBlur", parameters: [kCIInputRadiusKey: 2 * max(radius / step, 1.5).rounded() + 1])
                    .cropped(to: smallExtent)
            }
            guard let coef = Self.kernels["dtCoef"]?.apply(extent: smallExtent, arguments: [smallBox(small.cropped(to: smallExtent)), epsilon])
            else { return nil }
            return smallBox(coef).insertingIntermediate(cache: false).clampedToExtent().samplingLinear()
                .transformed(by: CGAffineTransform(scaleX: step, y: step)).cropped(to: extent)
        }

        /// The picture (linear) with one region's detail sliders applied everywhere; the caller
        /// blends it in by the region's mask. Added detail that darkens counts `darkShare` of
        /// itself (Face Enhance's Hair; softening, negative sliders, is left alone).
        func apply(_ a: EditSettings.MaskAdjustments, darkShare: Double = 1) -> CIImage {
            let t = DetailTuning.self
            func k(_ amount: Double, _ gain: Double, limited: Bool) -> Double {
                let x = min(max(amount, -1), 1)
                return x > 0 ? x * gain * (limited ? noiseLimit : 1) : x * t.soften
            }
            var out = encoded
            func dark(_ amount: Double) -> Double { amount > 0 ? darkShare : 1 }
            if let s = sharp, a.usesSharpening {
                out = run("dtPlain", out, [s, k(a.sharpening, t.sharpeningGain, limited: true), dark(a.sharpening)])
            }
            if let b = texture, a.usesTexture { out = run("dtGuided", out, [b, k(a.texture, t.textureGain, limited: true), dark(a.texture)]) }
            if let mean = colourMean, a.softensTexture {
                out = run("dtChroma", out, [mean, min(-a.texture * t.chromaGain, 1), t.chromaThreshold])
            }
            if let b = clarity, a.usesClarity { out = run("dtGuided", out, [b, k(a.clarity, t.clarityGain, limited: false), dark(a.clarity)]) }
            return out.applyingFilter("CISRGBToneCurveToLinear").cropped(to: extent)
        }

        /// The picture (linear) with every region's Texture, Clarity and Sharpening at once: at each
        /// pixel, the whole frame's (`amounts.whole`) plus each mask's own by its mask
        /// (`amounts.masked`), so overlapping masks add up and nothing is detailed twice.
        func apply(_ amounts: DetailAmounts) -> CIImage {
            let t = DetailTuning.self
            let placeholder = encoded
            let w = amounts.whole
            let arguments: [Any] = [
                encoded, sharp ?? placeholder, texture ?? placeholder, clarity ?? placeholder, colourMean ?? placeholder,
                amounts.masked ?? CIImage(color: .black).cropped(to: extent),
                CIVector(x: w.sharpening, y: w.texture, z: w.clarity, w: 0),
                CIVector(x: t.sharpeningGain * noiseLimit, y: t.textureGain * noiseLimit, z: t.clarityGain, w: t.soften),
                CIVector(x: sharp == nil ? 0 : 1, y: texture == nil ? 0 : 1, z: clarity == nil ? 0 : 1, w: colourMean == nil ? 0 : 1),
                CIVector(x: t.chromaGain, y: t.chromaThreshold, z: 0, w: 0),
            ]
            let out = Self.kernels["dtSummed"]?.apply(extent: extent, arguments: arguments) ?? encoded
            return out.applyingFilter("CISRGBToneCurveToLinear").cropped(to: extent)
        }

        /// `masked` with `own`'s Texture, Clarity and Sharpening added where `mask` is.
        func adding(_ own: EditSettings.MaskAdjustments, mask: CIImage, to masked: CIImage?) -> CIImage {
            let base = masked ?? CIImage(color: .black).cropped(to: extent)
            return Self.kernels["dtAddAmount"]?.apply(extent: extent, arguments: [
                base, mask, CIVector(x: own.sharpening, y: own.texture, z: own.clarity, w: 0),
            ]) ?? base
        }

        /// A kernel taking (the picture so far, the original encoded, `arguments`…).
        private func run(_ name: String, _ image: CIImage, _ arguments: [Any]) -> CIImage {
            Self.kernels[name]?.apply(extent: extent, arguments: [image, encoded] + arguments) ?? image
        }

        private static let kernels = MetalKernels.colorKernels(source, label: "Detail")

        static let source = """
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
        // What's added, k × detail, at `dark` of itself where it darkens.
        static float added(float k, float detail, float dark) {
            float v = k * detail;
            return v < 0.0 ? dark * v : v;
        }
        // image + k × (d − smoothed d), d from the original picture.
        [[stitchable]] float4 dtGuided(coreimage::sample_t image, coreimage::sample_t px, coreimage::sample_t coef, float k, float dark) {
            float d = luma(px.rgb) - 0.5;
            float detail = d - (coef.r * d + coef.g);
            return float4(image.rgb + added(k, detail, dark), image.a);
        }
        // Colour (less luminance) toward its window mean by `share`, where they differ by less
        // than `limit`: blotches even out, edges and real colour detail don't move.
        [[stitchable]] float4 dtChroma(coreimage::sample_t image, coreimage::sample_t px, coreimage::sample_t mean,
                                       float share, float limit) {
            float3 c = px.rgb - luma(px.rgb), m = mean.rgb - luma(mean.rgb), d = m - c;
            float w = clamp(1.0 - length(d) / limit, 0.0, 1.0);
            return float4(image.rgb + share * w * d, image.a);
        }
        // Each pixel's amounts (red Sharpening, green Texture, blue Clarity) with `own`'s added by
        // the mask.
        [[stitchable]] float4 dtAddAmount(coreimage::sample_t amount, coreimage::sample_t mask, float4 own) {
            return float4(amount.rgb + mask.r * own.rgb, 1.0);
        }
        static float dtK(float a, float gain, float soften) {
            a = clamp(a, -1.0, 1.0);
            return a > 0.0 ? a * gain : a * soften;
        }
        // Every band at once, each from the original picture (as `apply` one region at a time),
        // at this pixel's amounts: `whole` plus `masked` (red Sharpening, green Texture, blue
        // Clarity). `gains`: theirs, with `soften` in w. `have`: which bands (and, in w, the
        // colour mean) were made. `chroma`: Texture's colour smoothing gain and limit.
        [[stitchable]] float4 dtSummed(coreimage::sample_t px, coreimage::sample_t blur, coreimage::sample_t tex,
                                       coreimage::sample_t clar, coreimage::sample_t mean, coreimage::sample_t masked,
                                       float4 whole, float4 gains, float4 have, float4 chroma) {
            float3 a = whole.rgb + masked.rgb;
            float l = luma(px.rgb), d = l - 0.5;
            float add = 0.0;
            if (have.x > 0.0) add += dtK(a.x, gains.x, gains.w) * (l - luma(blur.rgb));
            if (have.y > 0.0) add += dtK(a.y, gains.y, gains.w) * (d - (tex.r * d + tex.g));
            if (have.z > 0.0) add += dtK(a.z, gains.z, gains.w) * (d - (clar.r * d + clar.g));
            float3 out = px.rgb + add;
            if (have.w > 0.0 && a.y < -0.001) {
                float3 c = px.rgb - l, m = mean.rgb - luma(mean.rgb), dd = m - c;
                float w = clamp(1.0 - length(dd) / chroma.y, 0.0, 1.0);
                out += min(-a.y * chroma.x, 1.0) * w * dd;
            }
            return float4(out, px.a);
        }
        // image + k × (luminance − its blur).
        [[stitchable]] float4 dtPlain(coreimage::sample_t image, coreimage::sample_t px, coreimage::sample_t blur, float k, float dark) {
            return float4(image.rgb + added(k, luma(px.rgb) - luma(blur.rgb), dark), image.a);
        }
        """
    }
}

/// When a camera's noise starts to show in added detail (a `CameraTraits.detailNoise`):
/// positive Texture and Sharpening at full strength up to `cleanISO` (effective: ISO pushed by
/// Exposure), falling in stops to `noisyShare` at `noisyISO`.
public struct DetailNoise: Sendable, Equatable {
    public let cleanISO: Double
    public let noisyISO: Double
    public let noisyShare: Double

    public init(cleanISO: Double, noisyISO: Double, noisyShare: Double) {
        self.cleanISO = cleanISO
        self.noisyISO = noisyISO
        self.noisyShare = noisyShare
    }

    /// First guesses from the X-T1: tune at 100 % on the owner's high-ISO frames. Every camera's
    /// until one is measured.
    public static let standard = DetailNoise(cleanISO: 800, noisyISO: 6400, noisyShare: 0.2)
}

/// A frame's noise, for holding added detail back: its ISO (a merge's divided by its frames of
/// light, `Source.noiseISO`) and its camera's points.
public struct FrameNoise: Sendable, Equatable {
    public let iso: Double
    public let points: DetailNoise

    public init(iso: Double, points: DetailNoise) {
        self.iso = iso
        self.points = points
    }
}

