import CoreImage

/// What sharpening adds to the picture, as a picture (the eye beside RAW Sharpening and
/// Sharpening): mid grey where it adds nothing, lighter and darker by what all of it adds to
/// brightness, boosted `boost`×, so only the sharpened edges show.
///
/// All of it: RAW Sharpening (on the decode, `LibRawBacking.detail`), the Detail tool's
/// Sharpening and every mask's (on the finished picture, `DetailBands`), measured in the
/// finished picture, so it shows where they really land after the tone curve and film stock.
///
/// The engine makes it only when a render asks for it (`PhotoEngine.RenderRequest.sharpeningMap`,
/// `renderDetail`): nothing it holds is made from the map, so it's never a preview, an analysis
/// or a mask.
public enum SharpeningMap {
    /// How many times what sharpening adds is boosted to show.
    static let boost = 10.0

    /// `s` with the Detail tool's and every mask's Sharpening off (what the finish sharpens).
    /// Its decode is the edit's own, so what was measured of that (`EditAnalysis`) still fits.
    static func finishedWithoutSharpening(_ s: EditSettings) -> EditSettings {
        var plain = s
        plain.sharpening = 0
        for i in plain.layers.indices { plain.layers[i].adjustments.sharpening = 0 }
        return plain
    }

    /// `finishedWithoutSharpening` with RAW Sharpening off too: what to decode the plain picture
    /// with.
    static func decodedWithoutSharpening(_ s: EditSettings, source: EditRenderer.Source) -> EditSettings {
        var plain = finishedWithoutSharpening(s)
        if var noise = s.noise ?? source.tunedNoise {
            noise.sharpness = 0
            plain.noise = noise
        }
        return plain
    }

    /// The map from the finished picture (`sharpened`) and the same without sharpening (`plain`),
    /// both linear, at the same size: mid grey plus the boosted difference in brightness.
    static func compose(sharpened: CIImage, plain: CIImage) -> CIImage {
        let e = sharpened.extent
        guard let kernel = kernels["smCompose"],
              let map = kernel.apply(extent: e, arguments: [
                  sharpened.applyingFilter("CILinearToSRGBToneCurve"), plain.applyingFilter("CILinearToSRGBToneCurve"), boost,
              ])
        else { return sharpened }
        return map.applyingFilter("CISRGBToneCurveToLinear").cropped(to: e)
    }

    private static let kernels = MetalKernels.colorKernels(source, label: "Sharpening map")

    static let source = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    // Mid grey, with what sharpening adds to brightness boosted (both encoded).
    [[stitchable]] float4 smCompose(coreimage::sample_t sharpened, coreimage::sample_t plain, float boost) {
        float3 w = float3(0.2126, 0.7152, 0.0722);
        float a = dot(sharpened.rgb, w), b = dot(plain.rgb, w);
        float g = clamp(0.5 + boost * (a - b), 0.0, 1.0);
        return float4(g, g, g, 1.0);
    }
    """
}
