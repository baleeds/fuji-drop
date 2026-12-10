import CoreImage
import Foundation

/// Lens Blur (docs/BOKEH-PLAN.md v1; `EditSettings.lensBlur`, each mask's `lensBlur`): the bokeh
/// already in a photo made smoother, as a faster lens would have left it. On the decoded light,
/// first of all (defocus is optical), in one blur:
///
/// - How much (`strength`, 0…1): the Detail tool's Lens Blur over the whole frame, each mask's
///   added where its mask is (−1…1: more behind the subject, none on a lamppost).
/// - The blur added at each point follows the blur already there (`DefocusMap`): its radius is
///   strength × `stretch` × σ, so what's in focus stays as it is, mask or not, the subject's own
///   falloff (a far shoulder) is smoothed as the background is, and the far background gets the
///   most. At Lens Blur 1 the blur there is about doubled (two stops faster).
/// - Gathered only from what's already out of focus (`blur(light · w) / blur(w)`), so anything
///   sharp never bleeds into it (no halo); and, with a Subject, in depth order: the subject's soft
///   parts only from the subject, the rest only from the rest, so no background colour on a soft
///   shoulder and no subject on the background behind it.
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
    /// The gather's weights shrunk by this (px at 1500), so no sharp edge, and nothing across the
    /// subject's edge, is gathered.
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
        let most = s.lensBlurMost
        guard !e.isInfinite, e.width >= 16, e.height >= 16, most > 0.001,
              let weight = kernels["lbWeight"], let part = kernels["lbPart"], let weigh = kernels["lbWeigh"],
              let gather = kernels["lbGather"], let gatherDepth = kernels["lbGatherDepth"],
              let add = kernels["lbAdd"], let composite = kernels["lbComposite"] else { return light }
        // How much at each point: the whole frame's, then each mask's added where its mask is
        // (clamped to 0…1 in the composite).
        let whole = min(max(s.lensBlur, 0), 1)
        var strength = CIImage(color: CIColor(red: CGFloat(whole), green: CGFloat(whole), blue: CGFloat(whole))).cropped(to: e)
        for layer in s.lensBlurLayers {
            guard let m = layers.mask(layer) else { continue }
            let a = min(max(layer.adjustments.lensBlur, -1), 1)
            strength = add.apply(extent: e, arguments: [strength, m, a]) ?? strength
        }
        let sigma = defocus(masks: masks, guide: guide)
        // In front: the Subject, laid over the picture (nil without one: one gather).
        let front = layers.mask(.subject)

        let long = Double(max(e.width, e.height))
        // Picture pixels per pixel of the defocus map's unit (1500 px).
        let unit = long / DefocusMap.longEdge
        let widest = max(radiusAtOne * long * most, 1)
        // A pixel's radius, 0…1 of the widest: strength × map × gain.
        let gain = Double(DefocusMap.sigmaMax) * unit * stretch / widest
        let sigmaMax = Double(DefocusMap.sigmaMax)

        // The light and the weights at the working size: what's out of focus, and with a Subject,
        // split into it and the rest, each choked so nothing is gathered across its edge.
        let k = min(1, (EditRenderer.quality == .interactive ? interactiveWorkLongEdge : workLongEdge) / long)
        let focus = weight.apply(extent: e, arguments: [sigma, focusRamp.lo / sigmaMax, focusRamp.hi / sigmaMax]) ?? sigma
        let chokePx = choke * unit * k
        let own = shrunk(light, by: k)
        func weights(_ w: CIImage) -> (num: CIImage, den: CIImage) {
            var small = shrunk(w, by: k)
            if chokePx >= 0.5 { small = EditRenderer.morphed(small, by: -chokePx) }
            return (weigh.apply(extent: own.extent, arguments: [own, small]) ?? own, small)
        }
        let parts = front.map { f in
            [false, true].map { near in weights(part.apply(extent: e, arguments: [focus, f, near ? 1.0 : 0.0]) ?? focus) }
        } ?? [weights(focus)]
        let smallFront = front.map { shrunk($0, by: k) }
        let slices: [CIImage] = (1...4).map { i in
            let r = widest * k * Double(i) / 4
            let g: CIImage?
            if let smallFront, parts.count == 2 {
                let (rest, near) = (parts[0], parts[1])
                g = gatherDepth.apply(extent: own.extent, arguments: [
                    soft(rest.num, radius: r), soft(rest.den, radius: r), soft(near.num, radius: r), soft(near.den, radius: r),
                    own, smallFront, reach.lo, reach.hi,
                ])
            } else {
                g = gather.apply(extent: own.extent, arguments: [
                    soft(parts[0].num, radius: r), soft(parts[0].den, radius: r), own, reach.lo, reach.hi,
                ])
            }
            return enlarged(g ?? own, to: e)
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
            light, slices[0], slices[1], slices[2], slices[3], strength, sigma, grain, gain, noiseRamp, noise,
        ])?.cropped(to: e) ?? light
    }

    /// The blur already there (`DefocusMap`, σ / its most), over the guide: measured once per
    /// decode (it follows the guide, not a slider), and held, so Show Blur Map shares it.
    static func defocus(masks: EditMasks, guide: CIImage) -> CIImage {
        let matte = masks.mattedSubject ?? masks.subject?.subject
        return EditRenderer.held("lens blur defocus", from: [matte], precise: true) {
            DefocusMap.image(guide: guide, matte: matte) ?? CIImage(color: .black).cropped(to: guide.extent)
        }
    }

    /// Show Blur Map's tint (`MaskOverlay.blurMap`): what Lens Blur would smooth, the more out of
    /// focus the stronger; what's in focus dimmed, as outside a shown mask. Full at σ `shownFull`
    /// px (at 1500).
    static func blurMapTint(masks: EditMasks, guide: CIImage) -> CIImage? {
        guard let kernel = kernels["lbShowMap"] else { return nil }
        let e = guide.extent
        let sigmaMax = Double(DefocusMap.sigmaMax)
        return kernel.apply(extent: e, arguments: [
            guide, defocus(masks: masks, guide: guide), focusRamp.lo / sigmaMax, shownFull / sigmaMax,
            MaskOverlay.outsideDim, MaskOverlay.strength,
        ])?.cropped(to: e)
    }

    /// Show Blur Map's colour is full at this σ (px at 1500): a far background, about.
    static let shownFull = 8.0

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

        // What's gathered from: where the blur already there (the defocus map, σ / its most) is
        // past the focus ramp.
        [[stitchable]] float4 lbWeight(coreimage::sample_t sigma, float lo, float hi) {
            float w = smoothstep(lo, hi, sigma.r);
            return float4(w, w, w, 1.0);
        }

        // The weights split by depth: the subject's part (near 1) or the rest's.
        [[stitchable]] float4 lbPart(coreimage::sample_t w, coreimage::sample_t front, float near) {
            float f = clamp(front.r, 0.0, 1.0);
            float p = w.r * (near > 0.5 ? f : 1.0 - f);
            return float4(p, p, p, 1.0);
        }

        // A mask's Lens Blur added to the strength where its mask is.
        [[stitchable]] float4 lbAdd(coreimage::sample_t strength, coreimage::sample_t mask, float amount) {
            float s = strength.r + amount * clamp(mask.r, 0.0, 1.0);
            return float4(s, s, s, 1.0);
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

        // In depth order: the subject's gather on the subject, the rest's on the rest, each the
        // pixel's own light where too little of its part is in reach.
        [[stitchable]] float4 lbGatherDepth(coreimage::sample_t numRest, coreimage::sample_t denRest,
                                            coreimage::sample_t numNear, coreimage::sample_t denNear,
                                            coreimage::sample_t own, coreimage::sample_t front, float lo, float hi) {
            float3 rest = mix(own.rgb, numRest.rgb / max(denRest.r, 1e-5), smoothstep(lo, hi, denRest.r));
            float3 near = mix(own.rgb, numNear.rgb / max(denNear.r, 1e-5), smoothstep(lo, hi, denNear.r));
            return float4(mix(rest, near, clamp(front.r, 0.0, 1.0)), 1.0);
        }

        // Show Blur Map: the picture grey, tinted blue the more it's out of focus (to `full`),
        // dimmed where it's in focus. Opaque: laid over the picture.
        [[stitchable]] float4 lbShowMap(coreimage::sample_t guide, coreimage::sample_t sigma, float lo, float full,
                                        float dim, float strength) {
            float grey = dot(guide.rgb, float3(0.2126, 0.7152, 0.0722));
            grey = clamp((grey - 0.5) * 0.8 + 0.5 - 0.15, 0.0, 1.0) * 1.5;
            float t = smoothstep(lo, full, sigma.r);
            float3 tint = float3(0.25, 0.55, 1.0) * min(grey, 1.0);
            float3 g = float3(grey * (1.0 - dim));
            float3 c = mix(g, mix(float3(min(grey, 1.0)), tint, strength), t);
            return float4(c, 1.0);
        }

        // Each pixel's radius (strength × the blur already there × gain, 0…1 of the widest) picks
        // between the sharp light and the four slices (¼, ½, ¾ and all of the widest); with noise
        // (grain about ½) as the photo's, ∝ √light, where it's smoothed. Strength 0: the sharp light.
        [[stitchable]] float4 lbComposite(coreimage::sample_t sharp, coreimage::sample_t q1, coreimage::sample_t q2,
                                          coreimage::sample_t q3, coreimage::sample_t q4, coreimage::sample_t strength,
                                          coreimage::sample_t sigma, coreimage::sample_t grain,
                                          float gain, float noiseRamp, float noise) {
            float r = clamp(clamp(strength.r, 0.0, 1.0) * sigma.r * gain, 0.0, 1.0);
            float s = r * 4.0;
            float3 b = s < 1.0 ? mix(sharp.rgb, q1.rgb, s)
                     : s < 2.0 ? mix(q1.rgb, q2.rgb, s - 1.0)
                     : s < 3.0 ? mix(q2.rgb, q3.rgb, s - 2.0)
                     : mix(q3.rgb, q4.rgb, min(s - 3.0, 1.0));
            float l = max(dot(b, float3(0.2126, 0.7152, 0.0722)), 0.0);
            float3 n = (grain.rgb - 0.5) * (sqrt(noise * l) * smoothstep(0.0, 1.0, r * noiseRamp));
            return float4(b + n, 1.0);
        }
        """
}
