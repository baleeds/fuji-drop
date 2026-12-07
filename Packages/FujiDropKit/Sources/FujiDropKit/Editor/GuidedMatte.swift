import CoreImage
import Foundation

/// Classical image matting on a trimap, guided-filter style (He, Sun & Tang; the "fast guided
/// filter"): any mask's edge set by the picture (`docs/MASK-REFINEMENT-RESEARCH.md`).
///
/// 1. The trimap: within `Settings.band` of the mask's edge it's unsure; beyond, the mask stands
///    (sure in, sure out).
/// 2. In each small window (`Settings.radius` px at the working size) the mask is fitted as a
///    linear function of the picture's colour (`Settings.eps` regularises it: edges with less
///    contrast than about √eps are smoothed over). Where colour changes abruptly, so does the
///    result (a hard edge, a strand of hair); where it changes gradually, it ramps (a blurred
///    edge, a window's glow). There's no rule for sharp or soft: both come from the picture.
/// 3. The fit's coefficients, which are smooth, are enlarged and applied to the full-size
///    picture, so edges are as sharp as the picture's; the result replaces the mask in the
///    unsure band only.
///
/// By default the picture is linear light (`Settings.linear`): light from two things in one
/// pixel adds linearly, so that's where the share is a linear function of colour.
enum GuidedMatte {
    struct Settings: Hashable, CustomStringConvertible {
        /// How far either side of the mask's edge is unsure, a fraction of the long edge.
        var band: Double
        /// The fit's window radius, in pixels at the working size.
        var radius: Double
        /// Regularisation on colour (0…1 scale): larger smooths over fainter edges.
        var eps: Double
        /// Fit on linear light (true) or the sRGB-encoded picture.
        var linear: Bool
        /// The working size's long edge, pixels.
        var workingLongEdge: Double = 1536
        /// Adaptive (`refineAdaptive`): fitted at each of these window radii, blended per pixel by
        /// how well each explains the mask there, with `eps` scaled per window by its colour
        /// contrast. Empty: one fit at `radius` with `eps` as it is.
        var radii: [Double] = []
        /// Gated (nil: not): where a pixel is a trusted blend of the region's and the outside's
        /// local colours (`EdgeBlend` `edgeAlpha`'s test, the region on this side), the fit is held
        /// to the share its colour gives, the more tightly the more it's trusted: the fit's
        /// softness can't reach a neighbour the colour says isn't the region (spill).
        var gate: EdgeBlend.Side? = nil
        /// Gated: how far past the mask's edge it may grow, a fraction of the long edge (strands of
        /// hair are near the head; a street lamp in the bokeh behind it isn't).
        var growReach: Double = 0.006
        /// Gated: deeper inside the mask than this (a fraction of the long edge) it stands, so
        /// what's in the region and like the outside (a child's skin by snow) isn't taken out. By
        /// distance, not by the mask's value: Vision's masks are 1 right up to their edge.
        var protectDepth: Double = 0.01

        var description: String {
            String(format: "band %.3f radius %@ eps %.0e %@ at %.0f", band,
                   radii.isEmpty ? String(format: "%.0f", radius) : radii.map { String(format: "%.0f", $0) }.joined(separator: "/") + " adaptive",
                   eps, linear ? "linear" : "encoded", workingLongEdge)
        }
    }

    /// `mask` (over `guide`, the renderer's sRGB-encoded mask guide) matted in its unsure band.
    /// `mask` as it is if a kernel is missing or the picture is empty.
    static func refine(_ mask: CIImage, guide: CIImage, _ s: Settings) -> CIImage {
        if !s.radii.isEmpty { return refineAdaptive(mask, guide: guide, s) }
        let e = guide.extent
        guard !e.isInfinite, e.width >= 2, e.height >= 2, let k = Kernels.shared else { return mask }
        let fitted = fit(mask, guide: guide, s, k)
        guard let side = s.gate, let fitted else { return fitted ?? mask }
        // The gate: the sides' local colours in linear light (`EdgeBlend.sides`, at its working size).
        let light = guide.applyingFilter("CISRGBToneCurveToLinear")
        guard let w = EdgeBlend.Work(e) else { return fitted }
        let small = w.shrink(mask)
        let r = max(1, s.growReach * w.long)
        // Where it may grow: the mask widened by `growReach`, softly.
        let near = w.blurred(small.clampedToExtent().applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: r])
            .cropped(to: w.rect), r / 2)
        // Deep inside: the mask narrowed by `protectDepth`, softly.
        let d = max(1, s.protectDepth * w.long)
        let deep = w.blurred(small.clampedToExtent().applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: d])
            .cropped(to: w.rect), d / 3)
        guard let (inside, outside) = EdgeBlend.sides(w.shrink(light), small, w),
              let gated = k.gate.apply(extent: e, arguments: [fitted, light, w.enlarge(w.rendered(inside)), w.enlarge(w.rendered(outside)),
                                                               side.rawValue, mask, w.enlarge(w.rendered(near)), w.enlarge(w.rendered(deep))])
        else { return fitted }
        return gated.cropped(to: e)
    }

    private static func fit(_ mask: CIImage, guide: CIImage, _ s: Settings, _ k: Kernels) -> CIImage? {
        let e = guide.extent
        let picture = s.linear ? guide.applyingFilter("CISRGBToneCurveToLinear") : guide
        let scale = min(1, s.workingLongEdge / max(e.width, e.height))
        let work = CGRect(x: 0, y: 0, width: (e.width * scale).rounded(), height: (e.height * scale).rounded())
        let origin = CGAffineTransform(translationX: -e.minX, y: -e.minY)
        func shrink(_ image: CIImage) -> CIImage {
            image.transformed(by: origin).clampedToExtent()
                .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
                .cropped(to: work).insertingIntermediate(cache: false)
        }
        func box(_ image: CIImage) -> CIImage {
            image.clampedToExtent().applyingFilter("CIBoxBlur", parameters: [kCIInputRadiusKey: s.radius]).cropped(to: work)
        }
        let up = origin.scaledBy(x: scale, y: scale).inverted()
        func enlarged(_ image: CIImage) -> CIImage {
            image.insertingIntermediate(cache: false).clampedToExtent().transformed(by: up).cropped(to: e)
        }
        let i = shrink(picture), p = shrink(mask)
        // The unsure band: the mask's edge widened both ways, softly.
        let r = max(1, s.band * max(work.width, work.height))
        let outer = p.clampedToExtent().applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: r]).cropped(to: work)
        let inner = p.clampedToExtent().applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: r]).cropped(to: work)
        guard let ii = k.squares.apply(extent: work, arguments: [i]), let ij = k.crosses.apply(extent: work, arguments: [i]),
              let ip = k.product.apply(extent: work, arguments: [i, p]),
              let a = k.slope.apply(extent: work, arguments: [box(i), box(p), box(ip), box(ii), box(ij), s.eps]),
              let b = k.intercept.apply(extent: work, arguments: [a, box(i), box(p)]),
              let unsure = k.unsure.apply(extent: work, arguments: [outer, inner]),
              let out = k.apply.apply(extent: e, arguments: [enlarged(box(a)), enlarged(box(b)), picture, mask,
                                                              enlarged(unsure.applyingGaussianBlur(sigma: r / 2).cropped(to: work))])
        else { return nil }
        return out.cropped(to: e).insertingIntermediate(cache: false)
    }

    /// Adaptive: fitted at each radius in `s.radii`, with `s.eps` scaled per window by its colour
    /// contrast (the weighted guided filter: less smoothing on strong edges, more on faint or flat
    /// ones, relative to the picture's mean), and the fits blended per pixel by how well each
    /// explains the mask in its windows (a strand of hair is explained by small windows, a wide
    /// blur by large ones). The unsure band as `refine`.
    static func refineAdaptive(_ mask: CIImage, guide: CIImage, _ s: Settings) -> CIImage {
        let e = guide.extent
        guard !e.isInfinite, e.width >= 2, e.height >= 2, let k = Kernels.shared else { return mask }
        let picture = s.linear ? guide.applyingFilter("CISRGBToneCurveToLinear") : guide
        let scale = min(1, s.workingLongEdge / max(e.width, e.height))
        let work = CGRect(x: 0, y: 0, width: (e.width * scale).rounded(), height: (e.height * scale).rounded())
        let origin = CGAffineTransform(translationX: -e.minX, y: -e.minY)
        func shrink(_ image: CIImage) -> CIImage {
            image.transformed(by: origin).clampedToExtent()
                .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
                .cropped(to: work).insertingIntermediate(cache: false)
        }
        let up = origin.scaledBy(x: scale, y: scale).inverted()
        func enlarged(_ image: CIImage) -> CIImage {
            image.insertingIntermediate(cache: false).clampedToExtent().transformed(by: up).cropped(to: e)
        }
        let i = shrink(picture), p = shrink(mask)
        guard let ii = k.squares.apply(extent: work, arguments: [i]), let ij = k.crosses.apply(extent: work, arguments: [i]),
              let ip = k.product.apply(extent: work, arguments: [i, p]), let pp = k.square1.apply(extent: work, arguments: [p])
        else { return mask }
        // The picture's mean colour variance in the smallest windows, for scaling eps.
        let r0 = s.radii.min() ?? s.radius
        func box(_ image: CIImage, _ r: Double) -> CIImage {
            image.clampedToExtent().applyingFilter("CIBoxBlur", parameters: [kCIInputRadiusKey: r]).cropped(to: work)
        }
        guard let variance0 = k.variance.apply(extent: work, arguments: [box(i, r0), box(ii, r0)]) else { return mask }
        var mean = [Float](repeating: 0, count: 4)
        EditRenderer.context.render(variance0.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: work)]),
                                    toBitmap: &mean, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        let meanVariance = Double(mean[0])
        // Each radius: its coefficients (a, b) and its fit's error, averaged over the windows.
        var fits: [(a: CIImage, b: CIImage, err: CIImage)] = []
        for r in s.radii {
            let mi = box(i, r), mp = box(p, r)
            guard let a = k.slopeW.apply(extent: work, arguments: [mi, mp, box(ip, r), box(ii, r), box(ij, r), s.eps, meanVariance]),
                  let b = k.intercept.apply(extent: work, arguments: [a, mi, mp]),
                  let err = k.error.apply(extent: work, arguments: [a, mi, mp, box(ip, r), box(pp, r)])
            else { return mask }
            fits.append((enlarged(box(a, r)), enlarged(box(b, r)), enlarged(box(err, r))))
        }
        let band = max(1, s.band * max(work.width, work.height))
        let outer = p.clampedToExtent().applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: band]).cropped(to: work)
        let inner = p.clampedToExtent().applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: band]).cropped(to: work)
        guard fits.count == 3, let unsure = k.unsure.apply(extent: work, arguments: [outer, inner]),
              let out = k.apply3.apply(extent: e, arguments: [fits[0].a, fits[0].b, fits[0].err, fits[1].a, fits[1].b, fits[1].err,
                                                               fits[2].a, fits[2].b, fits[2].err, picture, mask,
                                                               enlarged(unsure.applyingGaussianBlur(sigma: band / 2).cropped(to: work))])
        else { return mask }
        return out.cropped(to: e)
    }

    /// Metal kernels, compiled once. Images carry alpha 1; values in RGB.
    private struct Kernels: @unchecked Sendable {
        let product, squares, crosses, slope, intercept, unsure, apply: CIColorKernel
        let square1, variance, slopeW, error, apply3, gate: CIColorKernel

        static let shared: Kernels? = {
            let k = MetalKernels.colorKernels(source, label: "Guided matte")
            guard let product = k["gtProduct"], let squares = k["gtSquares"], let crosses = k["gtCrosses"],
                  let slope = k["gtSlope"], let intercept = k["gtIntercept"], let unsure = k["gtUnsure"], let apply = k["gtApply"],
                  let square1 = k["gtSquare1"], let variance = k["gtVariance"], let slopeW = k["gtSlopeW"], let error = k["gtError"],
                  let apply3 = k["gtApply3"], let gate = k["gtGate"]
            else { return nil }
            return Kernels(product: product, squares: squares, crosses: crosses, slope: slope, intercept: intercept,
                           unsure: unsure, apply: apply, square1: square1, variance: variance, slopeW: slopeW, error: error, apply3: apply3, gate: gate)
        }()

        static let source = """
        #include <CoreImage/CoreImage.h>
        using namespace metal;

        [[stitchable]] float4 gtProduct(coreimage::sample_t i, coreimage::sample_t p) {
            return float4(i.rgb * p.r, 1);
        }
        [[stitchable]] float4 gtSquares(coreimage::sample_t i) {
            return float4(i.rgb * i.rgb, 1);
        }
        [[stitchable]] float4 gtCrosses(coreimage::sample_t i) {
            return float4(i.r * i.g, i.r * i.b, i.g * i.b, 1);
        }

        // a = (Σ + eps·I)⁻¹ cov(I, p), from the window means.
        [[stitchable]] float4 gtSlope(coreimage::sample_t mi, coreimage::sample_t mp, coreimage::sample_t mip,
                                      coreimage::sample_t mii, coreimage::sample_t mij, float eps) {
            float3 m = mi.rgb, c = mip.rgb - m * mp.r;
            float rr = mii.r - m.x * m.x + eps, gg = mii.g - m.y * m.y + eps, bb = mii.b - m.z * m.z + eps;
            float rg = mij.r - m.x * m.y, rb = mij.g - m.x * m.z, gb = mij.b - m.y * m.z;
            float d = determinant(float3x3(float3(rr, rg, rb), float3(rg, gg, gb), float3(rb, gb, bb)));
            if (!(d > eps * eps * eps * 0.25)) { return float4(0, 0, 0, 1); }
            float3x3 inv = float3x3(
                float3(gg * bb - gb * gb, rb * gb - rg * bb, rg * gb - rb * gg),
                float3(rb * gb - rg * bb, rr * bb - rb * rb, rg * rb - rr * gb),
                float3(rg * gb - rb * gg, rg * rb - rr * gb, rr * gg - rg * rg)) * (1.0 / d);
            float3 a = inv * c;
            return float4(all(isfinite(a)) ? clamp(a, -1000.0, 1000.0) : float3(0), 1);
        }
        [[stitchable]] float4 gtIntercept(coreimage::sample_t a, coreimage::sample_t mi, coreimage::sample_t mp) {
            float b = mp.r - dot(a.rgb, mi.rgb);
            return float4(b, b, b, 1);
        }
        [[stitchable]] float4 gtSquare1(coreimage::sample_t p) {
            return float4(p.r * p.r, p.r * p.r, p.r * p.r, 1);
        }
        // A window's colour variance (the sum of the channels'), from its means.
        [[stitchable]] float4 gtVariance(coreimage::sample_t mi, coreimage::sample_t mii) {
            float v = max(dot(mii.rgb - mi.rgb * mi.rgb, float3(1.0)), 0.0);
            return float4(v, v, v, 1);
        }
        // As gtSlope, with eps scaled by the picture's mean variance (mv) over the window's: less
        // smoothing on strong edges, more on faint or flat windows.
        [[stitchable]] float4 gtSlopeW(coreimage::sample_t mi, coreimage::sample_t mp, coreimage::sample_t mip,
                                       coreimage::sample_t mii, coreimage::sample_t mij, float eps0, float mv) {
            float3 m = mi.rgb, c = mip.rgb - m * mp.r;
            float var = max(dot(mii.rgb - m * m, float3(1.0)), 0.0);
            float e0 = 1e-5;
            float eps = clamp(eps0 * (mv + e0) / (var + e0), eps0 * 0.05, eps0 * 20.0);
            float rr = mii.r - m.x * m.x + eps, gg = mii.g - m.y * m.y + eps, bb = mii.b - m.z * m.z + eps;
            float rg = mij.r - m.x * m.y, rb = mij.g - m.x * m.z, gb = mij.b - m.y * m.z;
            float d = determinant(float3x3(float3(rr, rg, rb), float3(rg, gg, gb), float3(rb, gb, bb)));
            if (!(d > eps * eps * eps * 0.25)) { return float4(0, 0, 0, 1); }
            float3x3 inv = float3x3(
                float3(gg * bb - gb * gb, rb * gb - rg * bb, rg * gb - rb * gg),
                float3(rb * gb - rg * bb, rr * bb - rb * rb, rg * rb - rr * gb),
                float3(rg * gb - rb * gg, rg * rb - rr * gb, rr * gg - rg * rg)) * (1.0 / d);
            float3 a = inv * c;
            return float4(all(isfinite(a)) ? clamp(a, -1000.0, 1000.0) : float3(0), 1);
        }
        // The window's fit error: the mask's variance less what the colour fit explains.
        [[stitchable]] float4 gtError(coreimage::sample_t a, coreimage::sample_t mi, coreimage::sample_t mp,
                                      coreimage::sample_t mip, coreimage::sample_t mpp) {
            float vp = max(mpp.r - mp.r * mp.r, 0.0);
            float3 c = mip.rgb - mi.rgb * mp.r;
            float err = max(vp - dot(a.rgb, c), 0.0);
            return float4(err, err, err, 1);
        }
        // Three fits blended by their errors (each weighted 1 / (error + δ)), in the unsure band (u);
        // the mask (m) elsewhere.
        [[stitchable]] float4 gtApply3(coreimage::sample_t a0, coreimage::sample_t b0, coreimage::sample_t e0,
                                       coreimage::sample_t a1, coreimage::sample_t b1, coreimage::sample_t e1,
                                       coreimage::sample_t a2, coreimage::sample_t b2, coreimage::sample_t e2,
                                       coreimage::sample_t i, coreimage::sample_t m, coreimage::sample_t u) {
            float d = 1e-4;
            float w0 = 1.0 / (e0.r + d), w1 = 1.0 / (e1.r + d), w2 = 1.0 / (e2.r + d);
            float q0 = dot(a0.rgb, i.rgb) + b0.r, q1 = dot(a1.rgb, i.rgb) + b1.r, q2 = dot(a2.rgb, i.rgb) + b2.r;
            float q = clamp((w0 * q0 + w1 * q1 + w2 * q2) / (w0 + w1 + w2), 0.0, 1.0);
            float v = mix(m.r, q, clamp(u.r, 0.0, 1.0));
            return float4(v, v, v, 1);
        }
        // The fit (f) held to the share the pixel's colour (l, linear) gives along the line from the
        // outside's local mean (b) to the region's (a), within 1 − trust of it: trusted where the
        // pixel is near that line and the sides are apart, the region on `side` (1 brighter, −1
        // darker, 0 either) — as EdgeBlend's edgeAlpha.
        // And it grows past the mask (m) only as far as it's trusted: where the colour can't vouch for
        // a pixel, the softness of the fit mustn't spread the region onto it (spill).
        // Only near the mask (n, the mask widened), on a stricter test (the pixel nearer the line).
        // And never deep inside it (p, the mask narrowed): there it stands, so what's in the region
        // and like the outside (a child's skin by snow) isn't taken out.
        [[stitchable]] float4 gtGate(coreimage::sample_t f, coreimage::sample_t l, coreimage::sample_t a,
                                     coreimage::sample_t b, float side, coreimage::sample_t m, coreimage::sample_t n,
                                     coreimage::sample_t p) {
            if (a.r < 0.0) { return f; }
            float3 d = a.rgb - b.rgb;
            float measured = clamp(dot(l.rgb - b.rgb, d) / max(dot(d, d), 1e-8), 0.0, 1.0);
            float offAxis = length(l.rgb - (b.rgb + measured * d)) / max(length(l.rgb), 1e-4);
            float la = dot(a.rgb, float3(0.2126, 0.7152, 0.0722)), lb = dot(b.rgb, float3(0.2126, 0.7152, 0.0722));
            float apart = (la - lb) / max(la + lb, 1e-6);
            apart = side > 0.5 ? apart : side < -0.5 ? -apart : abs(apart);
            float trust = (1.0 - smoothstep(0.1, 0.3, offAxis)) * smoothstep(0.05, 0.2, apart);
            float v = clamp(f.r, measured - (1.0 - trust), measured + (1.0 - trust));
            float growTrust = (1.0 - smoothstep(0.05, 0.15, offAxis)) * smoothstep(0.05, 0.2, apart) * clamp(n.r, 0.0, 1.0);
            v = min(v, m.r + growTrust * (1.0 - m.r));
            v = mix(v, m.r, clamp(p.r, 0.0, 1.0));
            return float4(v, v, v, 1);
        }
        // Unsure where the mask, widened (o) and narrowed (n), differ: 1 in the band, 0 where both
        // agree it's in or out.
        [[stitchable]] float4 gtUnsure(coreimage::sample_t o, coreimage::sample_t n) {
            float u = clamp(o.r - n.r, 0.0, 1.0);
            return float4(u, u, u, 1);
        }
        // The fit (a·I + b) in the unsure band (u), the mask (m) elsewhere.
        [[stitchable]] float4 gtApply(coreimage::sample_t a, coreimage::sample_t b, coreimage::sample_t i,
                                      coreimage::sample_t m, coreimage::sample_t u) {
            float q = clamp(dot(a.rgb, i.rgb) + b.r, 0.0, 1.0);
            float v = mix(m.r, q, clamp(u.r, 0.0, 1.0));
            return float4(v, v, v, 1);
        }
        """
    }
}
