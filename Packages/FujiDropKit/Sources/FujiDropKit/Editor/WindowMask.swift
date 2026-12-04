import CoreImage
import Foundation

/// The Windows mask, made to find the bright view outside: the scene model's window map laid
/// over the picture (`GuidedMask`), plus every bright pixel where the model leans window.
///
/// The model's map is coarse and, for small or narrow panes (a train's row of side windows, a
/// pane beside a big one), only half or less sure (0.15–0.5 in DSCF3478): too weak to survive the
/// guided fit, which keeps the bulk of a region. Those panes are the brightest things in a room,
/// so brightness finds them and places their edges: the pane, not its dark frame, which is room.
/// The bright part is then widened a little, softly, over the pane's out-of-focus rim, which is
/// nearly as bright: left out, it shows as a light outline once the view is darkened.
enum WindowMask {
    /// Where the model's (grid-cell-dilated) window probability counts, eased from `lean.lower`
    /// to `lean.upper`.
    static let lean = 0.08...0.25
    /// How bright the picture (the mask guide: sRGB-encoded, at the base exposure) must be, eased
    /// from `bright.lower` to `bright.upper`: a lit room (sunlit wood, a white cap) sits under, a
    /// view outside at or over white. Measured on DSCF3478 (a train car, Dec 4).
    static let bright = 0.55...0.80
    /// Grid cells the model's map is widened by, so a pane its blur half-missed is in reach.
    static let dilation = 2.0
    /// How far the bright part reaches past its edge, a fraction of the long edge (a Gaussian
    /// of this radius, taken where it's more).
    static let rim = 0.004

    private static let kernels = MetalKernels.colorKernels(source, label: "Window mask")

    private static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    static float ease(float a, float b, float x) {
        float t = clamp((x - a) / (b - a), 0.0, 1.0);
        return t * t * (3.0 - 2.0 * t);
    }

    // Where the model leans window (p.r) and the picture (g) is bright.
    [[stitchable]] float4 windowBright(coreimage::sample_t p, coreimage::sample_t g, float4 k) {
        float y = dot(g.rgb, float3(0.2126, 0.7152, 0.0722));
        float v = ease(k.x, k.y, p.r) * ease(k.z, k.w, y);
        return float4(v, v, v, 1.0);
    }

    // The most of the fitted mask, the bright part and its widened rim (twice its blur, so the
    // rim's inner half counts in full).
    [[stitchable]] float4 windowMost(coreimage::sample_t m, coreimage::sample_t b, coreimage::sample_t blur) {
        float v = max(m.r, max(b.r, min(2.0 * blur.r, 1.0)));
        return float4(v, v, v, 1.0);
    }
    """

    /// The Windows mask over `guide` (the renderer's mask guide), from `fitted` (the model's map
    /// already laid over it) and `map` (the model's grid). `fitted` as it is if a kernel is missing.
    static func refine(_ fitted: CIImage, map: CIImage, guide: CIImage) -> CIImage {
        let e = guide.extent, g = map.extent
        guard let bright = kernels["windowBright"], let most = kernels["windowMost"],
              !e.isInfinite, e.width >= 1, g.width >= 1, g.height >= 1 else { return fitted }
        let widened = map.clampedToExtent()
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: dilation])
            .cropped(to: g)
        // Smooth (bilinear) enlargement: the lean is a soft reach, the edges come from brightness.
        let reach = widened.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -g.minX, y: -g.minY))
            .transformed(by: CGAffineTransform(scaleX: e.width / g.width, y: e.height / g.height))
            .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
            .cropped(to: e)
        let k = CIVector(x: lean.lowerBound, y: lean.upperBound, z: self.bright.lowerBound, w: self.bright.upperBound)
        guard let b = bright.apply(extent: e, arguments: [reach, guide, k]) else { return fitted }
        let blur = b.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: rim * max(e.width, e.height)])
            .cropped(to: e)
        return most.apply(extent: e, arguments: [fitted, b, blur])?.cropped(to: e) ?? fitted
    }
}
