import CoreImage
import Foundation

/// The film engine's tunable constants (`docs/FILM-PLAN.md`, "Tunable constants"), in one place.
public enum FilmTuning {
    /// Shadows · Local and Highlights · Local defaults: how much of each slider acts by region
    /// (the rest by each pixel's own tone). From the owner's review of the prototype.
    public static let shadowsLocal = 0.20
    public static let highlightsLocal = 0.40
    /// Since edit version 12 the share follows the slider's strength (`docs/AUTO-PLAN.md`, A3):
    /// the default up to `localKnee`, then rising by the slope per unit of slider, up to
    /// `localMax`. Fitted to the owner's edits where they set the share by hand: Shadows
    /// (rms 0.03), and their recent Highlights (earlier edits left it at the default).
    static let localKnee = 0.15
    static let shadowsLocalSlope = 0.8
    static let highlightsLocalSlope = 0.5
    static let localMax = 0.8

    /// The share of Shadows (−1…1) that acts by region, from its strength.
    public static func shadowsLocal(for slider: Double) -> Double {
        min(shadowsLocal + shadowsLocalSlope * max(abs(slider) - localKnee, 0), localMax)
    }

    /// The share of Highlights (−1…1) that acts by region, from its strength.
    public static func highlightsLocal(for slider: Double) -> Double {
        min(highlightsLocal + highlightsLocalSlope * max(abs(slider) - localKnee, 0), localMax)
    }
    /// Black protection: Shadows fades out toward the photo's own black (the darkest 1 % of the
    /// base layer), capped at `blackCap` stops below mid-grey, over `blackWidth` stops.
    static let blackCap = -6.0
    static let blackWidth = 2.5
    /// The film base layer: self-guided filter on log2 luminance, radius a fraction of the long
    /// edge, ε in stops².
    static let localRadius = 0.02
    static let localEpsilon = 0.25
    /// Contrast (the edit's and the masks'): stops × (1 + `contrastStrength` · c) around mid-grey.
    static let contrastStrength = 0.6

    /// Highlights and Shadows (prototype `localtone.py` and `blend.py`), each in stops at full
    /// slider. Global: Y' = Y·(1 + a·k/(Y + k)) for Shadows, knee `k` 2 stops below mid-grey;
    /// Y' = Y / (1 + a·Y/(Y + k)) for Highlights, knee 1 above; `a` = 2^(strength · slider) − 1.
    /// Local: `strength` · slider stops, weighted by the region's brightness (Shadows all of it
    /// below −4.5 stops, none above −0.5; Highlights none below +0.3, all from +3). Each scaled
    /// so that alone, at full slider, it moves its band by the same L* (+8 for Shadows, −12 for
    /// Highlights; `blend.py`'s `KS`), so a slider means the same at any local share.
    static let shadowsGlobal = (knee: -2.0, strength: 1.6 * 0.68)
    static let shadowsLocalStrength = 1.6 * 1.34
    static let shadowsRegion = (full: -4.5, none: -0.5)
    static let highlightsGlobal = (knee: 1.0, strength: 1.4 * 0.75)
    static let highlightsLocalStrength = 1.4 * 0.78
    static let highlightsRegion = (none: 0.3, full: 3.0)
    /// Highlights and Shadows at full slider, as a multiple of the calibrated strength above
    /// (1 = the prototype's +8 / −12 L*): 1.25 after the owner's first review on the phone.
    static let toneReach = 1.25

    /// A mask's Highlights (`FilmLight.maskedTone`), per region (`MaskRegion.highlightsTuning`): a soft shoulder from where the stock
    /// renders a grey at `knee` luma (0–100, as the waveform shows it), easing in over `width`
    /// stops, then compressing by `slope` per stop at full slider (pulling down; lifting, the
    /// same the other way). Each pixel's stops above the knee are measured half from its own
    /// light, half from its region's (the base layer), so the bright end comes down as a whole
    /// and keeps its texture and shape. Skin: from the brightest normal skin, so it's glare and
    /// direct sun that come down (owner, Dec 4: "weighted towards glare", keeping the face's
    /// contrast). Windows: from the upper mid-tones, for a view outside several stops over.
    /// Background (Dec 9): for hand edits on a sunlit background behind people in shade; from a
    /// little higher than a window's view, so its sunlit mid-tones stay. Gentle: lifted with the
    /// people, the background sits on the stock's shoulder, where it moves little (DSCF4840's
    /// sunny grass at −100: 89 → 87 luma); the owner prefers its Exposure pulled for that.
    typealias Shoulder = (knee: Double, width: Double, slope: Double)
    static let skinHighlights: Shoulder = (knee: 68.0, width: 1.0, slope: 1.0)
    static let windowHighlights: Shoulder = (knee: 55.0, width: 1.5, slope: 0.8)
    static let backgroundHighlights: Shoulder = (knee: 62.0, width: 1.5, slope: 0.8)
    /// Gradients, the brush and smart selections: Background's to start with, as they can be over
    /// anything; its own so it can be tuned apart.
    static let drawnHighlights: Shoulder = (knee: 62.0, width: 1.5, slope: 0.8)
    /// Portrait's Person (docs/PORTRAIT-PLAN.md): the drawn masks' to start with, its own so it
    /// can be tuned apart.
    static let personHighlights: Shoulder = (knee: 62.0, width: 1.5, slope: 0.8)
    /// A mask's Shadows (version 32, `FilmLight.maskedTone`), every region alike: a soft toe from
    /// where the stock renders a grey at `knee` luma, easing in over `width` stops, then lifting by
    /// `slope` per stop below at full slider (deepening, the same the other way), measured half
    /// from the pixel and half from its region as Highlights is. The darkest stay put: the toe
    /// fades out from `depth` stops below the knee over `fade` more, by the pixel's own light,
    /// as the whole frame's Shadows keeps the photo's black. Starting values, not yet tuned.
    typealias Toe = (knee: Double, width: Double, slope: Double, depth: Double, fade: Double)
    static let maskShadows: Toe = (knee: 35.0, width: 1.5, slope: 0.4, depth: 5.0, fade: 2.5)
    /// The share of a pixel's stops measured from its region (`highlightsRegionShare`).
    static let highlightsRegionShare = 0.5
}

/// The film path's Light controls (`docs/FILM-PLAN.md` M4): Highlights, Shadows and the masks'
/// tone as a gain on the light before the stock, so they move light along the stock's own curve;
/// Whites and Blacks as paper levels after it. (Contrast is on the stock's log codes:
/// `FilmStock.render`.)
enum FilmLight {
    /// Core Image kernels, compiled once from Metal source. Each takes linear light in the
    /// working space and returns it with a gain in stops applied to every channel.
    private static let kernels = MetalKernels.colorKernels(source, label: "Film light")

    static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    static float ease(float a, float b, float x) {
        float t = clamp((x - a) / (b - a), 0.0, 1.0);
        return t * t * (3.0 - 2.0 * t);
    }

    static float luminance(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

    // A soft knee: x stops past it, eased in over w (quadratic), then linear. The masks' Highlights
    // shoulder and Shadows toe alike.
    static float softKnee(float x, float w) { return x < w ? x * x / (2.0 * w) : x - 0.5 * w; }

    // Highlights and Shadows. base.r: the region's luminance. In stops: mid-grey (x), the base
    // layer's shift to this decode (y), protected black (z). Shadows: global weight, a, knee
    // light, local stops (sh); then the same for Highlights (hi).
    [[stitchable]] float4 filmShadowsHighlights(coreimage::sample_t px, coreimage::sample_t base,
                                                float4 grey, float4 sh, float4 hi) {
        float mid = grey.x;
        float y = max(luminance(px.rgb), 0.0);
        float stops = log2(max(y, 1e-6) / mid);
        float region = log2(max(base.r, 1e-6) / mid) + grey.y;
        float shadows = sh.x * log2(1.0 + sh.y * sh.z / (y + sh.z))
            + sh.w * (1.0 - ease(\(FilmTuning.shadowsRegion.full), \(FilmTuning.shadowsRegion.none), region));
        shadows *= ease(grey.z, grey.z + \(FilmTuning.blackWidth), min(stops, region));
        float highlights = -hi.x * log2(1.0 + hi.y * y / (y + hi.z))
            + hi.w * ease(\(FilmTuning.highlightsRegion.none), \(FilmTuning.highlightsRegion.full), region);
        return float4(px.rgb * exp2(shadows + highlights), px.a);
    }

    // A mask region's Highlights, in stops: a soft shoulder above knee light k.x, k.y stops wide,
    // k.z per stop (negative pulls down), on stops measured from the pixel (luminance y) and its
    // region (base.r, at k.w stops less light; share r.x from the region).
    static float regionHighlights(float y, float base, float4 k, float4 r) {
        float region = max(base, 1e-6) * exp2(k.w);
        float x = max(mix(log2(max(y, 1e-6) / k.x), log2(region / k.x), r.x), 0.0);
        return clamp(k.z * softKnee(x, k.y), -6.0, 3.0);
    }

    // A mask region's Shadows, in stops: a soft toe below knee light s.x, s.y stops wide, s.z
    // per stop (positive lifts), on stops measured as regionHighlights' (region at s.w stops less
    // light; share r.x), fading out from r.y stops below the knee over r.z more by the pixel's own.
    static float regionShadows(float y, float base, float4 s, float4 r) {
        float region = max(base, 1e-6) * exp2(s.w);
        float pixel = log2(s.x / max(y, 1e-6));
        float x = max(mix(pixel, log2(s.x / region), r.x), 0.0);
        float kept = 1.0 - ease(r.y, r.y + r.z, pixel);
        return clamp(s.z * softKnee(x, s.y) * kept, -3.0, 3.0);
    }

    // A mask region's exposure, contrast (t: as filmRegionTone's p), Highlights (k, r: as
    // regionHighlights'; k.z 0 for none) and Shadows (s: as regionShadows'; s.z 0 for none) as
    // one gain in stops, scaled by the mask (m.r), so a half-masked pixel gets half the stops (not
    // half the light: −4 EV at half the mask is −2, where blending the light would leave it nearly
    // as bright as before). Highlights and Shadows read the light after the exposure.
    [[stitchable]] float4 filmMaskedTone(coreimage::sample_t px, coreimage::sample_t base, coreimage::sample_t m,
                                         float4 t, float4 k, float4 r, float4 s) {
        float y = max(luminance(px.rgb), t.z / 256.0);
        float g = clamp(t.x + (t.y - 1.0) * log2(y / t.z), -8.0, 8.0);
        float exposed = luminance(px.rgb) * exp2(g);
        if (k.z != 0.0) { g += regionHighlights(exposed, base.r, k, r); }
        if (s.z != 0.0) { g += regionShadows(exposed, base.r, s, r); }
        return float4(px.rgb * exp2(g * clamp(m.r, 0.0, 1.0)), px.a);
    }

    // A mask region's exposure (p.x stops) and contrast: (p.y − 1) × its stops from its mid-tone
    // (p.z, linear), on luminance, within ±8 stops.
    [[stitchable]] float4 filmRegionTone(coreimage::sample_t px, float4 p) {
        float y = max(luminance(px.rgb), p.z / 256.0);
        float g = clamp(p.x + (p.y - 1.0) * log2(y / p.z), -8.0, 8.0);
        return float4(px.rgb * exp2(g), px.a);
    }
    """

    private static func apply(_ name: String, _ image: CIImage, _ arguments: [Any]) -> CIImage {
        guard let kernel = kernels[name],
              let out = kernel.apply(extent: image.extent, arguments: [image] + arguments) else {
            assertionFailure("Film light kernel \(name) missing")
            return image
        }
        return out
    }

    /// Highlights and Shadows on linear light (`light`, decoded at `exposure`) for a stock
    /// whose input mid-grey is `middleGrey` (so the knees sit at the same place on every stock's
    /// curve). `base`: the analysis' base layer laid over the picture (nil: each pixel's own
    /// luminance, so no local part).
    /// `black` (tests): protected black in stops from this stock's mid-grey, instead of the
    /// photo's own capped at `FilmTuning.blackCap`. `neighbourhood` false: the regional share
    /// isn't done here (new edits do it on the frame's areas, `AreaTone`); the tone curve keeps
    /// the rest.
    static func shadowsHighlights(_ light: CIImage, settings s: EditSettings, middleGrey: Double,
                                  base: CIImage?, analysis: EditAnalysis?, black: Double? = nil,
                                  neighbourhood: Bool = true) -> CIImage {
        let t = FilmTuning.self
        // Not clamped: the sliders give −1…1, and the gate's calibration goes beyond.
        let shadows = s.shadows * t.toneReach, highlights = s.highlights * t.toneReach
        let shLocal = min(max(s.effectiveShadowsLocal, 0), 1), hiLocal = min(max(s.effectiveHighlightsLocal, 0), 1)
        // The base layer was measured from the analysis' decode; light now may be brighter.
        let shift = analysis.map { (s.baseExposure + s.exposure) - ($0.decodedWith.baseExposure + $0.decodedWith.exposure) } ?? 0
        // Stops vs this stock's mid-grey from stops vs 0.18.
        let black = black ?? min((analysis?.blackStops ?? t.blackCap) + shift + log2(0.18 / middleGrey), t.blackCap)
        let grey = CIVector(x: middleGrey, y: shift, z: black, w: 0)
        let local = neighbourhood ? 1.0 : 0.0
        let sh = CIVector(x: 1 - shLocal, y: pow(2, t.shadowsGlobal.strength * shadows) - 1,
                          z: middleGrey * pow(2, t.shadowsGlobal.knee), w: local * shLocal * t.shadowsLocalStrength * shadows)
        let hi = CIVector(x: 1 - hiLocal, y: pow(2, -t.highlightsGlobal.strength * highlights) - 1,
                          z: middleGrey * pow(2, t.highlightsGlobal.knee), w: local * hiLocal * t.highlightsLocalStrength * highlights)
        let region = base ?? EditRenderer.grey(light)
        return apply("filmShadowsHighlights", light, [region, grey, sh, hi])
    }

    /// A mask region's exposure and contrast on linear light, around `pivot` (its mid-tone in
    /// this light).
    static func regionTone(_ light: CIImage, exposure: Double, contrast: Double, pivot: Double) -> CIImage {
        apply("filmRegionTone", light, [CIVector(x: exposure, y: contrastPower(contrast), z: max(pivot, 1e-6), w: 0)])
    }

    /// A mask's Contrast (−1…1) as the power on its stops from its mid-tone.
    private static func contrastPower(_ contrast: Double) -> Double {
        1 + FilmTuning.contrastStrength * min(max(contrast, -1), 1)
    }

    /// A mask region's Exposure, Contrast (around `pivot`), Highlights (−1…1: negative pulls
    /// its bright end down, `MaskRegion.highlightsTuning`) and Shadows (−1…1: positive lifts its dark
    /// end, `FilmTuning.maskShadows`) on linear light as one gain in stops,
    /// scaled by `mask` (`filmMaskedTone`): blended in stops, not light, so a region darkened by
    /// several stops has no bright rim where its mask fades. `base`: the base layer (luminance)
    /// at `shift` stops less light than `light` (nil without Highlights and Shadows, which alone
    /// read it); `stock` and `exposure` (the edit's total): where the knees fall in this light.
    static func maskedTone(_ light: CIImage, mask: CIImage, adjustments a: EditSettings.MaskAdjustments, region: MaskRegion,
                           pivot: Double, base: CIImage?, shift: Double, stock: FilmStock, exposure: Double) -> CIImage {
        let t = CIVector(x: a.exposure, y: contrastPower(a.contrast), z: max(pivot, 1e-6), w: 0)
        var k = CIVector(x: 1, y: 1, z: 0, w: 0), sh = CIVector(x: 1, y: 1, z: 0, w: 0)
        let toe = FilmTuning.maskShadows
        let r = CIVector(x: FilmTuning.highlightsRegionShare, y: toe.depth, z: toe.fade, w: 0)
        if a.usesHighlights, base != nil {
            let h = region.highlightsTuning
            let knee = Self.light(rendering: h.knee, stock: stock, exposure: exposure)
            // The region's light is measured after its exposure (the kernel adds it to the pixel).
            k = CIVector(x: knee, y: h.width, z: h.slope * min(max(a.highlights, -1), 1), w: shift + a.exposure)
        }
        if a.usesShadows, base != nil {
            let knee = Self.light(rendering: toe.knee, stock: stock, exposure: exposure)
            sh = CIVector(x: knee, y: toe.width, z: toe.slope * min(max(a.shadows, -1), 1), w: shift + a.exposure)
        }
        let unread = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
        return apply("filmMaskedTone", light, [base ?? unread, mask, t, k, r, sh])
    }

    /// The grey linear light `stock` renders at `luma` (0–100; mean of the encoded channels, as
    /// the waveform reads a grey), decoded at `exposure`: bisection in stops, the stock's grey axis
    /// rising monotonically.
    static func light(rendering luma: Double, stock: FilmStock, exposure: Double) -> Double {
        let target = Float(luma / 100)
        var lo = -12.0, hi = 8.0
        for _ in 0..<30 {
            let mid = (lo + hi) / 2
            let v = stock.render(linear: SIMD3(repeating: Float(0.18 * pow(2, mid))), exposure: exposure)
            if (v.x + v.y + v.z) / 3 < target { lo = mid } else { hi = mid }
        }
        return 0.18 * pow(2, (lo + hi) / 2)
    }

    /// Whites and Blacks, −1…1, as paper levels on the stock's picture (display sRGB, encoded),
    /// as the classic curve moves them: Whites puts white at 1 − 0.15·w (positive clips sooner,
    /// negative dims); Blacks lifts the floor to 0.10·b, or crushes the darkest 0.12·|b| to black.
    static func levels(_ picture: CIImage, whites: Double, blacks: Double) -> CIImage {
        let w = min(max(whites, -1), 1), b = min(max(blacks, -1), 1)
        guard abs(w) > 0.001 || abs(b) > 0.001 else { return picture }
        let whiteIn = 1 - 0.15 * w, blackIn = 0.12 * max(-b, 0), blackOut = 0.10 * max(b, 0)
        let scale = (1 - blackOut) / (whiteIn - blackIn)
        let e = picture.extent
        guard let encoded = picture.matchedFromWorkingSpace(to: SRGB.extended),
              let out = EditRenderer.channelMatrix(encoded, scale: SIMD3(repeating: scale),
                                                   bias: SIMD3(repeating: blackOut - blackIn * scale))
                .matchedToWorkingSpace(from: SRGB.extended) else { return picture }
        return out.cropped(to: e)
    }
}
