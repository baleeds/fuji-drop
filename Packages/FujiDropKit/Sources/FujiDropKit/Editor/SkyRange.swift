import CoreImage
import Foundation

/// The Sky mask along its edges set by brightness: out-of-focus edges are blends, part sky and
/// part what's in front, so an edge pixel's brightness, between the nearby sky's and the nearby
/// foreground's, says how much sky it is. The mask follows that share within a short reach of
/// the fitted mask: off branches and leaves the sky edit would darken, onto the sky-bright rim
/// and gaps it would leave light.
///
/// Each side's brightness is the picture's luma averaged over nearby pixels the fitted mask is
/// sure of (sky, or not sky). Where they differ too little, the fitted mask stands.
///
/// Only in light where the sky is brighter than what's in front of it, read before the mask
/// (`EditMasks.classes`): sun, overcast, open shade (the most common case: a subject in shade
/// under a lit sky) and dusk (no direct light on the foreground). Not golden hour, night or
/// indoors. With snow, which can be as bright as the sky (and makes
/// for a well-exposed sky), the mask only shrinks: it never grows onto the snow.
enum SkyRange {
    /// Whether the Sky mask goes through `refine` (probes compare with and without).
    nonisolated(unsafe) static var enabled = true

    enum Mode { case off, reduce, full }
    /// The lights it runs in (`lights`), together over `lightFloor`; snow over `snowFloor` keeps
    /// the mask from growing.
    static let lights: [AutoAdjust.SceneClass] = [.sun, .overcast, .shade, .dusk]
    static let lightFloor = 0.5, snowFloor = 0.5

    /// What the photo's light and content allow (`PhotoReading.classes`): off without them.
    static func mode(_ classes: [AutoAdjust.SceneClass: Double]) -> Mode {
        guard lights.reduce(0, { $0 + (classes[$1] ?? 0) }) > lightFloor else { return .off }
        return (classes[.snow] ?? 0) > snowFloor ? .reduce : .full
    }
    /// How far past the fitted mask the sky can reach, a fraction of the long edge.
    static let spread = 0.006
    /// Where the fitted mask counts as sure sky, and as sure not sky.
    static let sureSky = 0.85...0.98, sureOther = 0.02...0.15
    /// The averaging's reach, a fraction of the long edge (a Gaussian's sigma); and the wider
    /// one used where the near one finds too little of a side.
    static let reach = 0.03, wideReach = 0.12
    /// How far inside the fitted mask brightness still decides, in `spread`s: further in, the
    /// mask stands (a deep blue between bright clouds is darker than the sky's average there,
    /// but no less sky).
    static let insideFactor = 3.0
    /// The difference (sRGB-encoded luma) between sky and foreground it goes by: none at
    /// `lower`, fully from `upper` (eased), so where the two come close it fades out rather than
    /// switching off at a hard border.
    static let contrast = 0.03...0.08
    /// The averaging runs at this long edge: the two sides change slowly.
    static let workingLongEdge = 512.0

    private static let kernels = MetalKernels.colorKernels(source, label: "Sky range")

    // Every image keeps alpha 1: Core Image treats alpha as coverage, not as a data channel.
    private static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    static float ease(float a, float b, float x) {
        float t = clamp((x - a) / (b - a), 0.0, 1.0);
        return t * t * (3.0 - 2.0 * t);
    }
    static float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

    // Luma times a side's weight (r) and the weight (g): sure sky for k.z = 0, sure not sky
    // for k.z = 1 (k.xy: where the fitted mask counts as sure).
    [[stitchable]] float4 skySide(coreimage::sample_t g, coreimage::sample_t m, float3 k) {
        float s = ease(k.x, k.y, m.r);
        float w = k.z > 0.5 ? 1.0 - s : s;
        return float4(luma(g.rgb) * w, w, 0, 1);
    }

    static float side(float2 near, float2 wide, float fallback) {
        if (near.y > 0.05) { return near.x / near.y; }
        if (wide.y > 0.01) { return wide.x / wide.y; }
        return fallback;
    }
    // Two one-channel maps in one image (r, g).
    [[stitchable]] float4 skyPair(coreimage::sample_t a, coreimage::sample_t b) {
        return float4(a.r, b.r, 0, 1);
    }

    // The two sides' brightness from their near and wide sums: sky (r, −1 if none found),
    // foreground (g).
    [[stitchable]] float4 skySides(coreimage::sample_t sn, coreimage::sample_t sw,
                                   coreimage::sample_t on, coreimage::sample_t ow) {
        float sky = side(sn.rg, sw.rg, -1.0);
        float other = side(on.rg, ow.rg, 0.4 * max(sky, 0.0));
        return float4(sky, other, 0, 1);
    }

    // m: the fitted mask; ri: it widened (r) and its sure inside (g); g: the picture; s: the two
    // sides' brightness; k.xy: the contrast it fades in over; k.z: 1 to let the mask grow, 0 to
    // only shrink it.
    [[stitchable]] float4 skyRange(coreimage::sample_t m, coreimage::sample_t ri, coreimage::sample_t g,
                                   coreimage::sample_t s, float3 k) {
        float sky = s.r, other = s.g;
        if (sky < 0.0) { return float4(m.r, m.r, m.r, 1); }
        float share = clamp((luma(g.rgb) - other) / max(sky - other, 0.001), 0.0, 1.0);
        float v = min(k.z > 0.5 ? max(m.r, ri.r) : m.r, share);
        // Faded out where sky and foreground come close in brightness.
        v = mix(m.r, v, ease(k.x, k.y, sky - other));
        // The fitted mask stands well inside it.
        v = max(v, min(m.r, ri.g));
        return float4(v, v, v, 1);
    }
    """

    /// `mask` (the Sky mask over `guide`, the renderer's sRGB-encoded mask guide) set by
    /// brightness along its edges as `mode` allows. `mask` as it is if a kernel is missing.
    static func refine(_ mask: CIImage, guide: CIImage, mode: Mode) -> CIImage {
        let e = guide.extent
        guard enabled, mode != .off, !e.isInfinite, e.width >= 2, e.height >= 2,
              let sideK = kernels["skySide"], let sidesK = kernels["skySides"], let rangeK = kernels["skyRange"],
              let pairK = kernels["skyPair"]
        else { return mask }
        let k = min(1, workingLongEdge / max(e.width, e.height))
        let toWork = CGAffineTransform(translationX: -e.minX, y: -e.minY).scaledBy(x: k, y: k)
        let work = CGRect(x: 0, y: 0, width: (e.width * k).rounded(), height: (e.height * k).rounded())
        let workLong = max(work.width, work.height)
        func shrink(_ image: CIImage) -> CIImage {
            image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
                .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
                .cropped(to: work).insertingIntermediate()
        }
        func blurred(_ image: CIImage, _ sigma: Double) -> CIImage {
            image.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: work)
        }
        func enlarge(_ image: CIImage) -> CIImage {
            image.insertingIntermediate().clampedToExtent().transformed(by: toWork.inverted()).cropped(to: e)
        }
        let small = shrink(mask), picture = shrink(guide)
        let near = reach * workLong, wide = wideReach * workLong, radius = max(1, spread * workLong)
        // Luma·weight and weight blurred together: their ratio is the side's weighted mean luma.
        guard let skySum = sideK.apply(extent: work, arguments: [picture, small, CIVector(x: sureSky.lowerBound, y: sureSky.upperBound, z: 0)]),
              let otherSum = sideK.apply(extent: work, arguments: [picture, small, CIVector(x: sureOther.lowerBound, y: sureOther.upperBound, z: 1)]),
              let sides = sidesK.apply(extent: work, arguments: [blurred(skySum, near), blurred(skySum, wide),
                                                                 blurred(otherSum, near), blurred(otherSum, wide)])
        else { return mask }
        let widened = blurred(small.clampedToExtent()
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: radius]).cropped(to: work), radius / 2)
        let inside = blurred(small.clampedToExtent()
            .applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: radius * insideFactor]).cropped(to: work), radius)
        guard let reaches = pairK.apply(extent: work, arguments: [widened, inside]) else { return mask }
        let limits = CIVector(x: contrast.lowerBound, y: contrast.upperBound, z: mode == .full ? 1 : 0)
        return rangeK.apply(extent: e, arguments: [mask, enlarge(reaches), guide, enlarge(sides), limits])?
            .cropped(to: e) ?? mask
    }
}
