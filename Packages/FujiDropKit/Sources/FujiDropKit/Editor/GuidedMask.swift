import CoreImage
import Foundation

/// Lays the scene model's coarse soft masks (96×64 maps) over a picture along its edges, in
/// colour.
///
/// `CIEdgePreserveUpsampleFilter` alone follows the picture's luminance only, in one jump from the
/// grid to full size, so an edge of colour but not of brightness (a red car against dark asphalt
/// and trees) stays a wide soft band. Here:
/// 1. the map is upsampled edge-preserving to a working size, `workingScale`× the grid (a
///    cell becomes 8×8 pixels), and steepened around 0.5;
/// 2. a colour guided filter (He, Sun & Tang) at that size fits the mask, in each small window,
///    as a linear function of the picture's sRGB-encoded colour, so it snaps to colour edges;
/// 3. the fit's coefficients, which are smooth, are enlarged to full size and applied to the
///    full-size picture ("fast guided filter"): edges as sharp as the picture's own;
/// 4. within bounds from the model: colour only decides where the model is unsure.
///
/// The picture's part (its working-size copy and window statistics) is built once per render
/// (`init`) and shared by every region (`refine`).
struct GuidedMask {
    /// Working size, in pixels per grid cell.
    static let workingScale = 8.0
    /// Window radius at the working size, in pixels: about one grid cell, the model's uncertainty.
    static let radius = 8.0
    /// The model's probabilities are steepened around 0.5 by this factor first, narrowing its
    /// soft band to where it's unsure: a window wholly inside one flat colour can't place an
    /// edge, so the filter only sharpens a band about as wide as its windows.
    static let steepness = 4.0
    /// Regularization on sRGB-encoded colour (0…1): edges with less contrast than about
    /// sqrt(eps) are smoothed over rather than followed. An absolute contrast, so the guide is the
    /// picture at its base exposure (`EditRenderer.filmFinish`): Exposure doesn't move the edges.
    static let eps = 0.002

    /// The full-size picture, sRGB-encoded (the renderer's mask guide).
    private let guide: CIImage
    /// Its working-size copy, at the origin, and that size.
    private let small: CIImage
    private let work: CGRect
    /// Window means of the colour, its squares and its cross products.
    private let mI, mII, mIJ: CIImage
    /// Working size to the picture.
    private let up: CGAffineTransform
    private let kernels: Kernels

    /// `guide`: the picture, sRGB-encoded; `gridWidth`: the scene maps' width. Nil if the
    /// kernels didn't compile or the picture is empty.
    init?(guide: CIImage, gridWidth: CGFloat) {
        let full = guide.extent
        guard !full.isInfinite, full.width >= 2, full.height >= 2, gridWidth >= 1, let kernels = Kernels.shared else { return nil }
        let s = min(1, gridWidth * Self.workingScale / full.width)
        let origin = guide.transformed(by: CGAffineTransform(translationX: -full.minX, y: -full.minY))
        // The working-size picture and its statistics are intermediates: every region's `refine`,
        // in every pass, reuses them instead of re-running the downscale and blurs.
        let shrunk = (s < 1
            ? origin.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: s, kCIInputAspectRatioKey: 1])
                .cropped(to: CGRect(x: 0, y: 0, width: (full.width * s).rounded(), height: (full.height * s).rounded()))
            : origin).insertingIntermediate(cache: false)
        let work = shrunk.extent
        guard let ii = kernels.squares.apply(extent: work, arguments: [shrunk]),
              let ij = kernels.crosses.apply(extent: work, arguments: [shrunk]) else { return nil }
        (self.guide, self.kernels, self.small, self.work) = (guide, kernels, shrunk, work)
        up = CGAffineTransform(translationX: full.minX, y: full.minY).scaledBy(x: full.width / work.width, y: full.height / work.height)
        (mI, mII, mIJ) = (Self.box(shrunk, work).insertingIntermediate(cache: false), Self.box(ii, work).insertingIntermediate(cache: false),
                          Self.box(ij, work).insertingIntermediate(cache: false))
    }

    private static func box(_ image: CIImage, _ work: CGRect) -> CIImage {
        image.clampedToExtent().applyingFilter("CIBoxBlur", parameters: [kCIInputRadiusKey: radius]).cropped(to: work)
    }

    /// One scene map laid over the picture. Nil if a kernel fails (the caller falls back to
    /// `EditRenderer.upsample`).
    func refine(_ map: CIImage) -> CIImage? {
        let k = kernels
        guard let p = k.steepen.apply(extent: work, arguments: [EditRenderer.upsample(map, guide: small), Self.steepness]),
              let ip = k.product.apply(extent: work, arguments: [small, p]) else { return nil }
        let mp = Self.box(p, work)
        guard let a = k.slope.apply(extent: work, arguments: [mI, mp, Self.box(ip, work), mII, mIJ, Self.eps]),
              let b = k.intercept.apply(extent: work, arguments: [a, mI, mp]) else { return nil }
        // Coefficients averaged over the windows, then enlarged to the picture. The steepened map
        // bounds the result: where the model is sure, it stands (a fit on colour would drop red
        // leaves from a green tree); only in its unsure band does colour decide.
        // The small coefficient maps are intermediates too: a region's mask is rebuilt for each pass
        // that uses it (dehaze, tone, clarity, colour), and Core Image's cache then fits it once.
        func enlarged(_ image: CIImage) -> CIImage { image.clampedToExtent().transformed(by: up) }
        let ma = Self.box(a, work).insertingIntermediate(cache: false), mb = Self.box(b, work).insertingIntermediate(cache: false)
        return k.apply.apply(extent: guide.extent, arguments: [enlarged(ma), enlarged(mb), guide, enlarged(p.insertingIntermediate(cache: false))])
    }

    /// Metal kernels, compiled once. Images carry alpha 1; values in RGB.
    private struct Kernels: @unchecked Sendable {
        let steepen, product, squares, crosses, slope, intercept, apply: CIColorKernel

        static let shared: Kernels? = {
            let k = MetalKernels.colorKernels(source, label: "Guided mask")
            guard let steepen = k["gmSteepen"], let product = k["gmProduct"], let squares = k["gmSquares"],
                  let crosses = k["gmCrosses"], let slope = k["gmSlope"], let intercept = k["gmIntercept"], let apply = k["gmApply"]
            else { return nil }
            return Kernels(steepen: steepen, product: product, squares: squares, crosses: crosses,
                           slope: slope, intercept: intercept, apply: apply)
        }()

        static let source = """
        #include <CoreImage/CoreImage.h>
        using namespace metal;

        [[stitchable]] float4 gmSteepen(coreimage::sample_t p, float k) {
            float q = clamp((p.r - 0.5) * k + 0.5, 0.0, 1.0);
            return float4(q, q, q, 1);
        }
        [[stitchable]] float4 gmProduct(coreimage::sample_t i, coreimage::sample_t p) {
            return float4(i.rgb * p.r, 1);
        }
        [[stitchable]] float4 gmSquares(coreimage::sample_t i) {
            return float4(i.rgb * i.rgb, 1);
        }
        [[stitchable]] float4 gmCrosses(coreimage::sample_t i) {
            return float4(i.r * i.g, i.r * i.b, i.g * i.b, 1);
        }

        // a = (Σ + eps·I)⁻¹ cov(I, p), from the window means.
        [[stitchable]] float4 gmSlope(coreimage::sample_t mi, coreimage::sample_t mp, coreimage::sample_t mip,
                                      coreimage::sample_t mii, coreimage::sample_t mij, float eps) {
            float3 m = mi.rgb, c = mip.rgb - m * mp.r;
            float rr = mii.r - m.x * m.x + eps, gg = mii.g - m.y * m.y + eps, bb = mii.b - m.z * m.z + eps;
            float rg = mij.r - m.x * m.y, rb = mij.g - m.x * m.z, gb = mij.b - m.y * m.z;
            float d = determinant(float3x3(float3(rr, rg, rb), float3(rg, gg, gb), float3(rb, gb, bb)));
            // The window means are half floats: a nearly flat window can come out indefinite.
            if (!(d > eps * eps * eps * 0.25)) { return float4(0, 0, 0, 1); }
            // Inverse of a symmetric 3×3 by cofactors.
            float3x3 inv = float3x3(
                float3(gg * bb - gb * gb, rb * gb - rg * bb, rg * gb - rb * gg),
                float3(rb * gb - rg * bb, rr * bb - rb * rb, rg * rb - rr * gb),
                float3(rg * gb - rb * gg, rg * rb - rr * gb, rr * gg - rg * rg)) * (1.0 / d);
            float3 a = inv * c;
            // A sane slope: the mask can't change faster than 0…1 over a 1/16 step of colour.
            return float4(all(isfinite(a)) ? clamp(a, -16.0, 16.0) : float3(0), 1);
        }
        [[stitchable]] float4 gmIntercept(coreimage::sample_t a, coreimage::sample_t mi, coreimage::sample_t mp) {
            float b = mp.r - dot(a.rgb, mi.rgb);
            return float4(b, b, b, 1);
        }

        [[stitchable]] float4 gmApply(coreimage::sample_t a, coreimage::sample_t b, coreimage::sample_t i,
                                      coreimage::sample_t p) {
            float lo = clamp(2.0 * p.r - 1.0, 0.0, 1.0), hi = clamp(2.0 * p.r, 0.0, 1.0);
            float q = clamp(dot(a.rgb, i.rgb) + b.r, lo, hi);
            return float4(q, q, q, 1);
        }
        """
    }
}

/// Core Image colour kernels compiled from Metal source, by name.
enum MetalKernels {
    static func colorKernels(_ source: String, label: String) -> [String: CIColorKernel] {
        do {
            // Each kernel used from a library of its own: Core Image keys the programs it builds
            // (a kernel fused with the transforms before it) by the library, so two kernels of
            // one library could be run in each other's place. The first comes from the first
            // compile; each other from a compile of its own.
            let all = try CIKernel.kernels(withMetalString: source).compactMap { $0 as? CIColorKernel }
            var out: [String: CIColorKernel] = [:]
            for (i, kernel) in all.enumerated() {
                out[kernel.name] = i == 0 ? kernel
                    : try CIKernel.kernels(withMetalString: source + "\n// \(label) \(kernel.name)\n")
                        .first { $0.name == kernel.name } as? CIColorKernel
            }
            return out
        } catch {
            StockLibrary.log.error("\(label, privacy: .public) kernels didn't compile: \(String(describing: error), privacy: .public)")
            return [:]
        }
    }
}
