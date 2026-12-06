import CoreImage
import Foundation

/// A mask along its edges set by how much of each pixel is the region: an out-of-focus edge is a
/// blend, part region and part what's beside it, so an edge pixel's place between the nearby
/// region's colour and the nearby outside's says how much of it is the region. The mask follows
/// that share within a short reach of its edge: off what's in front, onto the region's own rim
/// and gaps. `SkyRange` generalised to any mask (`docs/MASK-REFINEMENT-RESEARCH.md`).
///
/// Each side is the picture (the renderer's sRGB-encoded mask guide) averaged over nearby pixels
/// the mask is sure of (inside, or outside). By brightness (`Settings.colour` off), a pixel's
/// share is its luma's place between the two sides' lumas, as `SkyRange`; by colour, its colour's
/// place along the line from the outside's colour to the inside's, which also parts a white
/// snowfield from a blue sky or a pale window frame from the view. Where the sides differ too
/// little, the mask stands.
enum EdgeBlend {
    /// - luma: its brightness's place between the sides' (`SkyRange`);
    /// - colour: its colour's place along the line from the outside's colour to the inside's
    ///   (the same for a grey difference; also parts sides alike in brightness);
    /// - distance: 1 less its distance from the inside's colour over the outside's distance from
    ///   it (the same along that line; less for a colour off it, like white snow by a blue sky
    ///   when the outside is dark forest).
    enum Measure: String, Hashable { case luma, colour, distance }

    struct Settings: Hashable, CustomStringConvertible {
        /// How far past the mask's edge it reaches, a fraction of the long edge (`SkyRange.spread`).
        var reach: Double
        /// Whether the mask may grow (onto a bright rim and gaps) or only shrink.
        var grow: Bool
        /// How far inside the mask the share still decides, in `reach`es: further in, the mask
        /// stands. Deep for the sky (a deep blue between bright clouds is darker than the sky's
        /// average there, but branches in front of it aren't sky); shallow where what's inside
        /// can be any colour (the view through a window, dark branches and all, is the window).
        var depth: Double
        /// The difference between the sides it goes by (sRGB-encoded luma; by colour, the RMS
        /// of the channels' differences, the same for a grey difference): none at `lower`, fully
        /// from `upper`.
        var contrast: ClosedRange<Double>
        /// How a pixel's share is measured (`Measure`).
        var measure: Measure
        /// Only where the inside is brighter than the outside (by `contrast`, in luma), whatever
        /// the measure: a sky or a view through a window. Without it the colour share also acts
        /// where the outside is brighter, as pale rock under a deep blue sky (DSCF1737), and takes
        /// the rock's bluish shadows and the clouds by it partly out of the sky.
        var brighterInside = false

        var description: String {
            String(format: "reach %.3f depth %.1f %@ contrast %.2f–%.2f %@", reach, depth, grow ? "grow" : "shrink",
                   contrast.lowerBound, contrast.upperBound, measure.rawValue) + (brighterInside ? " brighter inside" : "")
        }
    }

    /// A region's settings in the photo's light and content (`EditMasks.classes`); nil where its
    /// mask isn't refined.
    /// - Sky: deep (branches in front of it aren't sky), growing onto the bright rim and gaps,
    ///   only shrinking with snow, off where the sky needn't be brighter (`SkyRange.mode`).
    /// - Windows (after `WindowMask`, which widens the bright panes over their rim): shallow (the
    ///   view through it, whatever its colours, is the window) and only shrinking (a white cap by
    ///   the pane, DSCF3478, is as pale as the view: growing takes it in).
    static func settings(_ region: MaskRegion, classes: [AutoAdjust.SceneClass: Double]) -> Settings? {
        switch region {
        case .sky:
            switch SkyRange.mode(classes) {
            case .off: return nil
            case .reduce: return Settings(reach: 0.006, grow: false, depth: 3, contrast: 0.03...0.08, measure: .colour, brighterInside: true)
            case .full: return Settings(reach: 0.006, grow: true, depth: 3, contrast: 0.03...0.08, measure: .colour, brighterInside: true)
            }
        case .windows:
            return Settings(reach: 0.006, grow: false, depth: 0.5, contrast: 0.03...0.08, measure: .colour, brighterInside: true)
        default: return nil
        }
    }

    /// Where the mask counts as sure inside, and as sure outside.
    static let sureInside = 0.85...0.98, sureOutside = 0.02...0.15
    /// The averaging's reach, a fraction of the long edge (a Gaussian's sigma); and the wider
    /// one used where the near one finds too little of a side.
    static let near = 0.03, wide = 0.12
    /// The averaging runs at this long edge: the two sides change slowly.
    static let workingLongEdge = 512.0

    private static let kernels = MetalKernels.colorKernels(source, label: "Edge blend")

    // Every image keeps alpha 1: Core Image treats alpha as coverage, not as a data channel.
    private static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    static float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

    // The picture's colour times a side's weight (rgb) and the weight (a, carried in a second
    // image): sure inside for k.z = 0, sure outside for k.z = 1 (k.xy: where the mask is sure).
    [[stitchable]] float4 edgeSide(coreimage::sample_t g, coreimage::sample_t m, float3 k) {
        float s = smoothstep(k.x, k.y, m.r);
        float w = k.z > 0.5 ? 1.0 - s : s;
        return float4(g.rgb * w, 1);
    }
    [[stitchable]] float4 edgeWeight(coreimage::sample_t m, float3 k) {
        float s = smoothstep(k.x, k.y, m.r);
        float w = k.z > 0.5 ? 1.0 - s : s;
        return float4(w, w, w, 1);
    }

    // A side's mean colour from its near and wide sums (colour, weight); `fallback` where neither
    // found enough.
    static float3 mean(float3 nc, float nw, float3 wc, float ww, float3 fallback) {
        if (nw > 0.05) { return nc / nw; }
        if (ww > 0.01) { return wc / ww; }
        return fallback;
    }
    // The inside's mean colour (−1 where none was found).
    [[stitchable]] float4 edgeInside(coreimage::sample_t nc, coreimage::sample_t nw,
                                     coreimage::sample_t wc, coreimage::sample_t ww) {
        return float4(mean(nc.rgb, nw.r, wc.rgb, ww.r, float3(-1.0)), 1);
    }
    // The outside's mean colour (0.4 of the inside's where none was found).
    [[stitchable]] float4 edgeOutside(coreimage::sample_t nc, coreimage::sample_t nw,
                                      coreimage::sample_t wc, coreimage::sample_t ww, coreimage::sample_t inside) {
        return float4(mean(nc.rgb, nw.r, wc.rgb, ww.r, 0.4 * max(inside.rgb, float3(0.0))), 1);
    }
    // Two one-channel maps in one image (r, g).
    [[stitchable]] float4 edgePair(coreimage::sample_t a, coreimage::sample_t b) {
        return float4(a.r, b.r, 0, 1);
    }

    // m: the mask; ri: it widened (r) and its sure inside (g); g: the picture; a, b: the inside's
    // and the outside's colour; k.xy: the contrast it fades in over; k.z: 1 to let the mask grow;
    // k.w: the measure (0 luma, 1 colour, 2 distance); j.x: 1 to act only where the inside is
    // brighter.
    [[stitchable]] float4 edgeBlend(coreimage::sample_t m, coreimage::sample_t ri, coreimage::sample_t g,
                                    coreimage::sample_t a, coreimage::sample_t b, float4 k, float2 j) {
        if (a.r < 0.0) { return float4(m.r, m.r, m.r, 1); }
        float share, contrast;
        if (k.w > 1.5) {
            float3 d = a.rgb - b.rgb;
            share = 1.0 - length(g.rgb - a.rgb) / max(length(d), 1e-3);
            contrast = length(d) / sqrt(3.0);
        } else if (k.w > 0.5) {
            float3 d = a.rgb - b.rgb;
            share = dot(g.rgb - b.rgb, d) / max(dot(d, d), 1e-6);
            contrast = length(d) / sqrt(3.0);
        } else {
            float inside = luma(a.rgb), outside = luma(b.rgb);
            share = (luma(g.rgb) - outside) / max(inside - outside, 0.001);
            contrast = inside - outside;
        }
        if (j.x > 0.5) { contrast = min(contrast, luma(a.rgb) - luma(b.rgb)); }
        share = clamp(share, 0.0, 1.0);
        float v = min(k.z > 0.5 ? max(m.r, ri.r) : m.r, share);
        // Faded out where the sides come close.
        v = mix(m.r, v, smoothstep(k.x, k.y, contrast));
        // The mask stands well inside it.
        v = max(v, min(m.r, ri.g));
        return float4(v, v, v, 1);
    }
    """

    /// `mask` (over `guide`, the renderer's sRGB-encoded mask guide) set along its edges by each
    /// pixel's share. `mask` as it is if a kernel is missing.
    static func refine(_ mask: CIImage, guide: CIImage, _ s: Settings) -> CIImage {
        let e = guide.extent
        guard !e.isInfinite, e.width >= 2, e.height >= 2,
              let sideK = kernels["edgeSide"], let weightK = kernels["edgeWeight"], let insideK = kernels["edgeInside"],
              let outsideK = kernels["edgeOutside"], let blendK = kernels["edgeBlend"], let pairK = kernels["edgePair"]
        else { return mask }
        let k = min(1, workingLongEdge / max(e.width, e.height))
        let origin = CGAffineTransform(translationX: -e.minX, y: -e.minY)
        let work = CGRect(x: 0, y: 0, width: (e.width * k).rounded(), height: (e.height * k).rounded())
        let workLong = max(work.width, work.height)
        func shrink(_ image: CIImage) -> CIImage {
            image.transformed(by: origin).clampedToExtent()
                .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
                .cropped(to: work).insertingIntermediate(cache: false)
        }
        func blurred(_ image: CIImage, _ sigma: Double) -> CIImage {
            image.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: work)
        }
        func enlarge(_ image: CIImage) -> CIImage {
            image.insertingIntermediate(cache: false).clampedToExtent().transformed(by: origin.scaledBy(x: k, y: k).inverted()).cropped(to: e)
        }
        let small = shrink(mask), picture = shrink(guide)
        let nearSigma = near * workLong, wideSigma = wide * workLong, radius = max(1, s.reach * workLong)
        // Colour·weight and weight blurred alike: their ratio is the side's weighted mean colour.
        func sums(_ outside: Bool) -> (near: (CIImage, CIImage), wide: (CIImage, CIImage))? {
            let sure = outside ? sureOutside : sureInside
            let v = CIVector(x: sure.lowerBound, y: sure.upperBound, z: outside ? 1 : 0)
            guard let c = sideK.apply(extent: work, arguments: [picture, small, v]),
                  let w = weightK.apply(extent: work, arguments: [small, v]) else { return nil }
            return ((blurred(c, nearSigma), blurred(w, nearSigma)), (blurred(c, wideSigma), blurred(w, wideSigma)))
        }
        guard let i = sums(false), let o = sums(true),
              let inside = insideK.apply(extent: work, arguments: [i.near.0, i.near.1, i.wide.0, i.wide.1]),
              let outside = outsideK.apply(extent: work, arguments: [o.near.0, o.near.1, o.wide.0, o.wide.1, inside])
        else { return mask }
        let widened = blurred(small.clampedToExtent()
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: radius]).cropped(to: work), radius / 2)
        let sureIn = blurred(small.clampedToExtent()
            .applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: radius * s.depth]).cropped(to: work), radius)
        guard let reaches = pairK.apply(extent: work, arguments: [widened, sureIn]) else { return mask }
        let limits = CIVector(x: s.contrast.lowerBound, y: s.contrast.upperBound, z: s.grow ? 1 : 0, w: [.luma: 0, .colour: 1, .distance: 2][s.measure]!)
        return blendK.apply(extent: e, arguments: [mask, enlarge(reaches), guide, enlarge(inside), enlarge(outside), limits,
                                                   CIVector(x: s.brighterInside ? 1 : 0, y: 0)])?
            .cropped(to: e) ?? mask
    }

    /// For the research probe (`EdgeBlendProbeTests`): how a region's mask is refined, instead of
    /// the renderer's own. Nil: as the renderer does.
    /// `unsnapped`: the model's map laid over the picture without the colour fit (`GuidedMask`)
    /// or any refinement; `none`: the colour fit alone; `rule`: the colour fit and the region's own
    /// rule (`WindowMask`), without Edge blend.
    enum Method: Hashable { case unsnapped, none, rule, current, blend(Settings) }
    nonisolated(unsafe) static var probe: [MaskRegion: Method] = [:]
}
