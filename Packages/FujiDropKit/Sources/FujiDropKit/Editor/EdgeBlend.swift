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
        /// How far past the mask's edge it reaches, a fraction of the long edge.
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
    static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    static float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

    // The pixel, any non-finite channel 0.
    [[stitchable]] float4 edgeFinite(coreimage::sample_t p) {
        return float4(select(float3(0), p.rgb, isfinite(p.rgb)), 1);
    }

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

    // A pixel (l) of α (m.r, `edgeAlpha`) region and 1 − α front, split into the two: the sides' local means
    // (a: region, b: front) scaled, per channel, by one factor so that α of the one and 1 − α of
    // the other add back up to it. Scaling, not adding a difference, keeps both parts positive
    // where the two sides are stops apart (a blown view by a wall): the region's for which = 0,
    // the front's for 1. Without a region mean (a < 0), the pixel for both.
    [[stitchable]] float4 edgeSplit(coreimage::sample_t l, coreimage::sample_t m, coreimage::sample_t a,
                                    coreimage::sample_t b, float which) {
        if (a.r < 0.0) { return l; }
        float al = clamp(m.r, 0.0, 1.0);
        float3 sum = al * max(a.rgb, 1e-5) + (1.0 - al) * max(b.rgb, 1e-5);
        float3 k = max(l.rgb, 0.0) / sum;
        float3 v = (which < 0.5 ? max(a.rgb, 1e-5) : max(b.rgb, 1e-5)) * k;
        return float4(v, l.a);
    }
    // The share α of the region in a pixel (l) of linear light (r): its place along the line from
    // the front's local mean (b) to the region's (a), measured in the light itself (the mask's own
    // share comes from the encoded picture, where a blown view and its glow look alike, though
    // stops apart), held to the mask; eased back to the mask where it's nearly whole, so what's
    // seen in the region (branches through a window) keeps its edit. And how far the pixel can be
    // trusted to be such a blend (g): only near that line (white snow by a blue sky over a dark
    // forest is off it) and where the region is the brighter side (a pale rock under a deep blue
    // sky, with cloud by it, reads as part rock). The mask, untrusted, without a region mean.
    // side: 1 where the region must be the brighter side, −1 the darker, 0 either.
    [[stitchable]] float4 edgeAlpha(coreimage::sample_t l, coreimage::sample_t m, coreimage::sample_t a,
                                    coreimage::sample_t b, float side) {
        if (a.r < 0.0) { return float4(m.r, 0, 0, 1); }
        float3 d = a.rgb - b.rgb;
        float t = dot(l.rgb - b.rgb, d) / max(dot(d, d), 1e-8);
        float measured = clamp(t, 0.0, 1.0);
        float v = mix(min(m.r, measured), m.r, smoothstep(0.8, 0.98, m.r));
        float3 off = l.rgb - (b.rgb + measured * d);
        float offAxis = length(off) / max(length(l.rgb), 1e-4);
        float la = dot(a.rgb, float3(0.2126, 0.7152, 0.0722)), lb = dot(b.rgb, float3(0.2126, 0.7152, 0.0722));
        float apart = (la - lb) / max(la + lb, 1e-6);
        apart = side > 0.5 ? apart : side < -0.5 ? -apart : abs(apart);
        // Clearly apart (15–40%): where the two are close (hair against a background like it),
        // splitting takes the edit from the region.
        float trust = (1.0 - smoothstep(0.1, 0.3, offAxis)) * smoothstep(0.15, 0.4, apart);
        return float4(v, trust, 0, 1);
    }
    // Edge matte: the mask (m) where the pixel (l, linear) isn't a trusted blend of the region's
    // local mean (a) and the front's (b) (as `edgeAlpha`: near the line between them, the sides
    // `side` and far enough apart); its share along that line where it is, within the mask widened
    // (w.r) and short of where the mask is nearly whole. It may grow the mask (strands of hair
    // against a sky the mask left out) as well as shrink it.
    [[stitchable]] float4 edgeMatte(coreimage::sample_t l, coreimage::sample_t m, coreimage::sample_t w,
                                    coreimage::sample_t a, coreimage::sample_t b, float side) {
        if (a.r < 0.0) { return float4(m.r, m.r, m.r, 1); }
        float3 d = a.rgb - b.rgb;
        float measured = clamp(dot(l.rgb - b.rgb, d) / max(dot(d, d), 1e-8), 0.0, 1.0);
        float offAxis = length(l.rgb - (b.rgb + measured * d)) / max(length(l.rgb), 1e-4);
        float la = dot(a.rgb, float3(0.2126, 0.7152, 0.0722)), lb = dot(b.rgb, float3(0.2126, 0.7152, 0.0722));
        float apart = (la - lb) / max(la + lb, 1e-6);
        apart = side > 0.5 ? apart : side < -0.5 ? -apart : abs(apart);
        float trust = (1.0 - smoothstep(0.1, 0.3, offAxis)) * smoothstep(0.05, 0.2, apart);
        float band = clamp(w.r, 0.0, 1.0) * (1.0 - smoothstep(0.8, 0.98, m.r));
        float v = mix(m.r, measured, trust * band);
        return float4(v, v, v, 1);
    }

    // α (m.r) of the edited region (r) and 1 − α of the front (f), where it's a trusted blend
    // (m.g); the renderer's own result (p) where it isn't.
    [[stitchable]] float4 edgeJoin(coreimage::sample_t r, coreimage::sample_t f, coreimage::sample_t m,
                                   coreimage::sample_t p) {
        float al = clamp(m.r, 0.0, 1.0);
        return float4(mix(p.rgb, al * r.rgb + (1.0 - al) * f.rgb, m.g), p.a);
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

    /// `image` with any non-finite channel 0 (as it is if the kernel is missing).
    static func finite(_ image: CIImage) -> CIImage {
        kernels["edgeFinite"]?.apply(extent: image.extent, arguments: [image]) ?? image
    }

    /// `mask` (over `guide`, the renderer's sRGB-encoded mask guide) set along its edges by each
    /// pixel's share. `mask` as it is if a kernel is missing.
    static func refine(_ mask: CIImage, guide: CIImage, _ s: Settings) -> CIImage {
        guard let w = Work(guide.extent), let blendK = kernels["edgeBlend"], let pairK = kernels["edgePair"] else { return mask }
        let small = w.shrink(mask)
        guard let (inside, outside) = sides(w.shrink(guide), small, w) else { return mask }
        let radius = max(1, s.reach * w.long)
        let widened = w.blurred(small.clampedToExtent()
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: radius]).cropped(to: w.rect), radius / 2)
        let sureIn = w.blurred(small.clampedToExtent()
            .applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: radius * s.depth]).cropped(to: w.rect), radius)
        guard let reaches = pairK.apply(extent: w.rect, arguments: [widened, sureIn]) else { return mask }
        let limits = CIVector(x: s.contrast.lowerBound, y: s.contrast.upperBound, z: s.grow ? 1 : 0, w: [.luma: 0, .colour: 1, .distance: 2][s.measure]!)
        let e = guide.extent
        return blendK.apply(extent: e, arguments: [mask, w.enlarge(reaches), guide, w.enlarge(inside), w.enlarge(outside), limits,
                                                   CIVector(x: s.brighterInside ? 1 : 0, y: 0)])?
            .cropped(to: e) ?? mask
    }

    /// A full-size picture's working copy (`workingLongEdge`) and back.
    struct Work {
        let extent: CGRect, rect: CGRect, scale: Double
        var long: Double { max(rect.width, rect.height) }
        private var origin: CGAffineTransform { CGAffineTransform(translationX: -extent.minX, y: -extent.minY) }

        init?(_ e: CGRect) {
            guard !e.isInfinite, e.width >= 2, e.height >= 2 else { return nil }
            extent = e
            scale = min(1, EdgeBlend.workingLongEdge / max(e.width, e.height))
            rect = CGRect(x: 0, y: 0, width: (e.width * scale).rounded(), height: (e.height * scale).rounded())
        }
        func shrink(_ image: CIImage) -> CIImage {
            image.transformed(by: origin).clampedToExtent()
                .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
                .cropped(to: rect).insertingIntermediate(cache: false)
        }
        func blurred(_ image: CIImage, _ sigma: Double) -> CIImage {
            image.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: rect)
        }
        /// `image` (working size) rendered now, as float pixels: what's built on it doesn't reach
        /// back to the full-size picture it came from, which a tiled full-size render would
        /// otherwise run again for every tile.
        func rendered(_ image: CIImage) -> CIImage {
            let w = Int(rect.width), h = Int(rect.height)
            var px = [Float](repeating: 0, count: w * h * 4)
            EditRenderer.context.render(image, toBitmap: &px, rowBytes: w * 16, bounds: rect, format: .RGBAf, colorSpace: nil)
            let data = px.withUnsafeBytes { Data($0) }
            return CIImage(bitmapData: data, bytesPerRow: w * 16, size: rect.size, format: .RGBAf, colorSpace: nil)
        }
        func enlarge(_ image: CIImage) -> CIImage {
            image.insertingIntermediate(cache: false).clampedToExtent()
                .transformed(by: origin.scaledBy(x: scale, y: scale).inverted()).cropped(to: extent)
        }
    }

    /// The inside's and the outside's local mean colour of `picture` (working size, as `small`,
    /// the mask): the inside −1 where none was found, the outside 0.4 of the inside's.
    static func sides(_ picture: CIImage, _ small: CIImage, _ w: Work) -> (inside: CIImage, outside: CIImage)? {
        guard let sideK = kernels["edgeSide"], let weightK = kernels["edgeWeight"], let insideK = kernels["edgeInside"],
              let outsideK = kernels["edgeOutside"] else { return nil }
        let nearSigma = near * w.long, wideSigma = wide * w.long
        // Colour·weight and weight blurred alike: their ratio is the side's weighted mean colour.
        func sums(_ outside: Bool) -> (near: (CIImage, CIImage), wide: (CIImage, CIImage))? {
            let sure = outside ? sureOutside : sureInside
            let v = CIVector(x: sure.lowerBound, y: sure.upperBound, z: outside ? 1 : 0)
            guard let c = sideK.apply(extent: w.rect, arguments: [picture, small, v]),
                  let wt = weightK.apply(extent: w.rect, arguments: [small, v]) else { return nil }
            return ((w.blurred(c, nearSigma), w.blurred(wt, nearSigma)), (w.blurred(c, wideSigma), w.blurred(wt, wideSigma)))
        }
        guard let i = sums(false), let o = sums(true),
              let inside = insideK.apply(extent: w.rect, arguments: [i.near.0, i.near.1, i.wide.0, i.wide.1]),
              let outside = outsideK.apply(extent: w.rect, arguments: [o.near.0, o.near.1, o.wide.0, o.wide.1, inside])
        else { return nil }
        return (inside, outside)
    }

    // MARK: Decontaminated edits

    /// A region's edit applied to its own light only (`docs/MASK-REFINEMENT-RESEARCH.md`,
    /// "Decontaminated edits"): an edge pixel is α of the region's light and 1 − α of what's in
    /// front, α the mask. Each pixel is split into the two (the nearest to the sides' local mean
    /// colours that adds back up to it), `edit` applied to the region's part alone, and the two
    /// added back: α · edit(region) + (1 − α) · front. With no edit, exactly the pixel; where the
    /// mask is 1, `edit` of the pixel; where it's 0, the pixel. Only where a pixel is a trusted
    /// blend of the two (`edgeAlpha`); `plain` (the renderer's usual result) elsewhere. `light`
    /// as `edit` sees it, linear.
    static func decontaminated(_ light: CIImage, mask: CIImage, plain: CIImage, side: Side,
                               _ edit: (CIImage) -> CIImage) -> CIImage? {
        let e = light.extent
        guard let w = Work(e), let splitK = kernels["edgeSplit"], let joinK = kernels["edgeJoin"],
              let alphaK = kernels["edgeAlpha"], let (inside, outside) = sides(w.shrink(light), w.shrink(mask), w)
        else { return nil }
        let a = w.enlarge(w.rendered(inside)), b = w.enlarge(w.rendered(outside))
        guard let alpha = alphaK.apply(extent: e, arguments: [light, mask, a, b, side.rawValue])?.insertingIntermediate(cache: false),
              let region = splitK.apply(extent: e, arguments: [light, alpha, a, b, 0.0]),
              let front = splitK.apply(extent: e, arguments: [light, alpha, a, b, 1.0])
        else { return nil }
        let r = region.insertingIntermediate(cache: false)
        return joinK.apply(extent: e, arguments: [edit(r).cropped(to: e), front, alpha, plain])?.cropped(to: e)
    }

    /// Edge matte (`docs/MASK-REFINEMENT-RESEARCH.md`): `mask` (over `guide`, the renderer's
    /// sRGB-encoded mask guide) set, within `reach` (a fraction of the long edge) of its edge, to
    /// each pixel's share of the region measured in linear light, where the pixel is a trusted blend
    /// of the region's and the front's local colours (`edgeMatte`). Unlike Edge blend it may grow
    /// the mask, onto what it left out that's partly the region (strands of hair). `mask` as it is
    /// if a kernel is missing.
    static func matte(_ mask: CIImage, guide: CIImage, reach: Double, side: Side) -> CIImage {
        let e = guide.extent
        let light = guide.applyingFilter("CISRGBToneCurveToLinear")
        guard let w = Work(e), let matteK = kernels["edgeMatte"] else { return mask }
        let small = w.shrink(mask)
        guard let (inside, outside) = sides(w.shrink(light), small, w) else { return mask }
        let radius = max(1, reach * w.long)
        let widened = w.blurred(small.clampedToExtent()
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: radius]).cropped(to: w.rect), radius / 2)
        return matteK.apply(extent: e, arguments: [light, mask, w.enlarge(w.rendered(widened)), w.enlarge(w.rendered(inside)),
                                                    w.enlarge(w.rendered(outside)), side.rawValue])?.cropped(to: e) ?? mask
    }

    /// Which side a region's light is, for decontaminated edits: a pixel is only split where the
    /// region is on that side of the front by enough (`edgeAlpha`).
    enum Side: Double { case brighter = 1, darker = -1, either = 0 }

    /// Sky and Windows are the brighter side (a pale rock under a deep blue sky, with cloud by it,
    /// reads as part rock otherwise); the rest either, until tried.
    static func side(_ region: MaskRegion) -> Side {
        if let probeSide { return probeSide }
        return region == .sky || region == .windows ? .brighter : .either
    }
    nonisolated(unsafe) static var probeSide: Side?

    /// For the research probe: decontaminated edits on (true) or off; nil: as the renderer does.
    nonisolated(unsafe) static var probeDecontaminate: Bool?

    /// For the research probe (`EdgeBlendProbeTests`): how a region's mask is refined, instead of
    /// the renderer's own. Nil: as the renderer does.
    /// `unsnapped`: the model's map laid over the picture without the colour fit (`GuidedMask`)
    /// or any refinement; `none`: the colour fit alone; `rule`: the colour fit and the region's own
    /// rule (`WindowMask`), without Edge blend.
    /// `matte(reach)`: Edge matte on the region's mask (any region, the Vision ones too).
    /// `guided(settings)`: guided-filter matting on a trimap (`GuidedMatte`), likewise.
    enum Method: Hashable { case unsnapped, none, rule, current, blend(Settings), matte(Double), guided(GuidedMatte.Settings) }
    nonisolated(unsafe) static var probe: [MaskRegion: Method] = [:]
}
