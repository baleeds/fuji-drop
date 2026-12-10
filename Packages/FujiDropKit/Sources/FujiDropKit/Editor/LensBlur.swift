import CoreImage
import Foundation

/// Lens Blur (docs/BOKEH-PLAN.md v1, `EditSettings.MaskAdjustments.lensBlur`): the bokeh already
/// in a photo made smoother, as a faster lens would have left it. On the decoded light, first of
/// all (defocus is optical), every layer's Lens Blur in one blur:
///
/// - Each layer adds its amount where its mask is (`strength`, the most of any layer) and its mask
///   to where the blur is laid in (`cover`, likewise).
/// - The blur added at each point follows the blur already there (`DefocusMap`): its radius is
///   strength × `stretch` × σ, so what's in focus stays as it is, mask or not, and the far
///   background gets the most. At Lens Blur 1 the blur there is about doubled (two stops faster).
/// - Gathered only from what's covered and already out of focus (`blur(light · w) / blur(w)`), so
///   the subject, or anything sharp, never bleeds into it (no halo).
/// - A soft round kernel (a disc with its edge rolled off, no bright rim), in four radius slices
///   at no more than `workLongEdge`, blended per pixel by its radius.
/// - Noise like the photo's put back on what's smoothed, so it doesn't go plastic.
enum LensBlur {
    /// The widest kernel, at Lens Blur 1: a share of the picture's long edge.
    static let radiusAtOne = 0.03
    /// The kernel's radius per σ of blur already there, at Lens Blur 1: σ √3 more doubles it (σs
    /// add in quadrature), and the soft kernel's σ is about 0.39 of its radius.
    static let stretch = 3.0.squareRoot() / 0.39
    /// What's gathered from: out of focus from σ 0.6 px (at the defocus map's 1500 px), fully from 1.6.
    static let focusRamp: (lo: Double, hi: Double) = (0.6, 1.6)
    /// The gather's weights shrunk by this (px at 1500), so no sharp edge is gathered.
    static let choke = 2.0
    /// The slices are blurred at no more than this long edge (`interactive` renders: less).
    static let workLongEdge = 1024.0, interactiveWorkLongEdge = 640.0
    /// Where less than this much weight is in reach, a pixel keeps its own light (nothing out of
    /// focus near it to gather).
    static let reach: (lo: Double, hi: Double) = (0.002, 0.02)
    /// The noise put back: its variance per unit of light at a 16 MP frame's pixel, at ISO 200 and
    /// white at 1 (`white`), rising with the ISO. Tune on RAFs (docs/BOKEH-PLAN.md).
    static let noiseAtISO200 = 6e-5
    /// The noise is put back fully where the radius is this much (px at 1500) or more.
    static let noiseFull = 6.0

    static func apply(_ light: CIImage, settings s: EditSettings, layers: EditRenderer.MaskResolver,
                      masks: EditMasks, guide: CIImage, noiseISO: Double?) -> CIImage {
        let e = light.extent
        guard !e.isInfinite, e.width >= 16, e.height >= 16,
              let weigh = kernels["lbWeigh"], let weight = kernels["lbWeight"], let gather = kernels["lbGather"],
              let composite = kernels["lbComposite"] else { return light }
        // Each layer's amount where its mask has anything, and its mask.
        var strength: CIImage?, cover: CIImage?
        var most = 0.0
        for layer in s.lensBlurLayers {
            guard let m = layers.mask(layer) else { continue }
            let a = min(max(layer.adjustments.lensBlur, 0), 1)
            let own = EditRenderer.channelMatrix(m, scale: SIMD3(repeating: 10 * a))
                .applyingFilter("CIColorClamp", parameters: ["inputMaxComponents": CIVector(x: a, y: a, z: a, w: 1)])
            strength = strength.map { larger($0, own, e) } ?? own
            cover = cover.map { larger($0, m, e) } ?? m
            most = max(most, a)
        }
        guard let strength, let cover, most > 0.001 else { return light }
        // The blur already there: measured once per decode (it follows the guide, not a slider).
        let matte = masks.mattedSubject ?? masks.subject?.subject
        let sigma = EditRenderer.held("lens blur defocus", from: [matte], precise: true) {
            DefocusMap.image(guide: guide, matte: matte) ?? CIImage(color: .black).cropped(to: e)
        }

        let long = Double(max(e.width, e.height))
        // Picture pixels per pixel of the defocus map's unit (1500 px).
        let unit = long / DefocusMap.longEdge
        let widest = max(radiusAtOne * long * most, 1)
        // A pixel's radius, 0…1 of the widest: strength × map × gain.
        let gain = Double(DefocusMap.sigmaMax) * unit * stretch / widest
        let sigmaMax = Double(DefocusMap.sigmaMax)

        // The light and the weights at the working size.
        let k = min(1, (EditRenderer.quality == .interactive ? interactiveWorkLongEdge : workLongEdge) / long)
        let w = weight.apply(extent: e, arguments: [cover, sigma, focusRamp.lo / sigmaMax, focusRamp.hi / sigmaMax]) ?? cover
        var small = shrunk(w, by: k)
        let chokePx = choke * unit * k
        if chokePx >= 0.5 { small = EditRenderer.morphed(small, by: -chokePx) }
        let own = shrunk(light, by: k)
        let num = weigh.apply(extent: own.extent, arguments: [own, small]) ?? own
        let slices: [CIImage] = (1...4).map { i in
            let r = widest * k * Double(i) / 4
            let gathered = gather.apply(extent: own.extent, arguments: [
                soft(num, radius: r), soft(small, radius: r), own, reach.lo, reach.hi,
            ]) ?? own
            return enlarged(gathered, to: e)
        }

        // Noise like the photo's: shot noise, its variance ∝ light, scaled to this render's pixels
        // (smaller ones average more of the frame's) and the decode's white.
        let white = pow(2, s.baseExposure + s.exposure)
        let pixel = min(1, long / FilmGrain.referenceLongEdge)
        let colour = 0.1
        let mixed = (colour * colour + (1 - colour) * (1 - colour)).squareRoot()
        let variance = noiseAtISO200 * max(noiseISO ?? 0, 0) / 200 * white * pixel * pixel
        let noise = variance / pow(FilmGrain.noiseDeviation * mixed, 2)
        let grain = FilmGrain.noise(texel: 1, extent: e, colour: colour)
        let noiseRamp = widest / unit / noiseFull

        return composite.apply(extent: e, arguments: [
            light, slices[0], slices[1], slices[2], slices[3], strength, sigma, cover, grain, gain, noiseRamp, noise,
        ])?.cropped(to: e) ?? light
    }

    /// The larger of two masks, each pixel.
    private static func larger(_ a: CIImage, _ b: CIImage, _ e: CGRect) -> CIImage {
        a.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: b]).cropped(to: e)
    }

    /// The soft kernel: a disc of 0.7 `radius` then a Gaussian of 0.18 (about tools/bokeh's cos²
    /// over `radius`: σ ≈ 0.39 of it, its edge rolled off, no rim). The edges extended.
    static func soft(_ image: CIImage, radius r: Double) -> CIImage {
        guard r >= 0.5 else { return image }
        let e = image.extent
        return image.clampedToExtent()
            .applyingFilter("CIDiscBlur", parameters: [kCIInputRadiusKey: 0.7 * r])
            .applyingGaussianBlur(sigma: 0.18 * r)
            .cropped(to: e)
    }

    /// `image` scaled down by `k` (Lanczos) to the origin; as it is when `k` is 1.
    static func shrunk(_ image: CIImage, by k: Double) -> CIImage {
        let e = image.extent
        let placed = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        guard k < 0.999 else { return placed.cropped(to: CGRect(origin: .zero, size: e.size)) }
        return placed.clampedToExtent()
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
            .cropped(to: CGRect(x: 0, y: 0, width: (e.width * k).rounded(.up), height: (e.height * k).rounded(.up)))
    }

    /// A working-size image (at the origin) enlarged smoothly over `e`: the gathers carry no fine
    /// detail.
    static func enlarged(_ image: CIImage, to e: CGRect) -> CIImage {
        let s = image.extent
        return image.clampedToExtent().samplingLinear()
            .transformed(by: CGAffineTransform(scaleX: e.width / s.width, y: e.height / s.height))
            .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
            .cropped(to: e)
    }

    private static let kernels = MetalKernels.colorKernels(source, label: "Lens blur")

    static let source = """
        #include <CoreImage/CoreImage.h>
        using namespace metal;

        // What's gathered from: the layers' cover where the blur already there (the defocus map,
        // σ / its most) is past the focus ramp.
        [[stitchable]] float4 lbWeight(coreimage::sample_t cover, coreimage::sample_t sigma, float lo, float hi) {
            float w = clamp(cover.r, 0.0, 1.0) * smoothstep(lo, hi, sigma.r);
            return float4(w, w, w, 1.0);
        }

        // The light counted by its weight.
        [[stitchable]] float4 lbWeigh(coreimage::sample_t light, coreimage::sample_t w) {
            return float4(light.rgb * w.r, 1.0);
        }

        // The weighted average, num / den; the pixel's own light where too little weight is in reach.
        [[stitchable]] float4 lbGather(coreimage::sample_t num, coreimage::sample_t den, coreimage::sample_t own,
                                       float lo, float hi) {
            float d = den.r;
            float3 g = num.rgb / max(d, 1e-5);
            return float4(mix(own.rgb, g, smoothstep(lo, hi, d)), 1.0);
        }

        // Each pixel's radius (strength × the blur already there × gain, 0…1 of the widest) picks
        // between the sharp light and the four slices (¼, ½, ¾ and all of the widest); laid in by
        // the cover, with noise (grain about ½) as the photo's, ∝ √light, where it's smoothed.
        [[stitchable]] float4 lbComposite(coreimage::sample_t sharp, coreimage::sample_t q1, coreimage::sample_t q2,
                                          coreimage::sample_t q3, coreimage::sample_t q4, coreimage::sample_t strength,
                                          coreimage::sample_t sigma, coreimage::sample_t cover, coreimage::sample_t grain,
                                          float gain, float noiseRamp, float noise) {
            float r = clamp(strength.r * sigma.r * gain, 0.0, 1.0);
            float s = r * 4.0;
            float3 b = s < 1.0 ? mix(sharp.rgb, q1.rgb, s)
                     : s < 2.0 ? mix(q1.rgb, q2.rgb, s - 1.0)
                     : s < 3.0 ? mix(q2.rgb, q3.rgb, s - 2.0)
                     : mix(q3.rgb, q4.rgb, min(s - 3.0, 1.0));
            float c = clamp(cover.r, 0.0, 1.0);
            float l = max(dot(b, float3(0.2126, 0.7152, 0.0722)), 0.0);
            float3 n = (grain.rgb - 0.5) * (sqrt(noise * l) * c * smoothstep(0.0, 1.0, r * noiseRamp));
            return float4(mix(sharp.rgb, b, c) + n, 1.0);
        }
        """
}
