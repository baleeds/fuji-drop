import CoreImage
import Foundation

/// The picture the scene model sees: the RAW as a finished photo, like the camera JPEGs it was
/// trained on, whatever the edit.
///
/// The editor's fixed decode (`EditMasks`) is the film engine's linear light: no tone curve, and
/// as exposed. Photos exposed under on purpose, to keep highlights, reach the model a stop or
/// more dark and flat, and it misreads them (a lakeside treeline as mountains). So the model gets
/// Core Image's default RAW look (tone curve, local tone mapping, highlights rolled into range),
/// exposed so the scene's log-average luminance is `target`. Only the RAW sets that exposure,
/// so the masks don't move while the edit's exposure is dragged.
///
/// Compared on the sample RAFs and a lakeside portrait (Dec 1, 2026): the same as the linear
/// decode on clear scenes, better on ambiguous ones (a treeline, a portrait's bokeh: more
/// greenery, fewer mountains).
enum SceneModelInput {
    /// Linear luminance the log-average is metered to (a camera JPEG's, about 0.38 encoded).
    static let target = 0.12
    /// Metering range, in stops. Core Image's default decode of an underexposed RAF often needs
    /// over 3.
    static let range = -1.0...4.0
    /// Decode size: the model's input is 768 px on the long edge; a little over, for its resize.
    static let longEdge = 1024.0

    /// The model's picture, RGBA8 sRGB, or nil if the RAW won't decode. `patches`: removals'
    /// fills put in, each matched to the light round it here (`RemovalPatches.applyMatched`).
    static func make(_ source: EditRenderer.Source, patches: [RemovalPatch] = []) -> CGImage? {
        guard let f = try? EditRenderer.rawFilter(source, settings: EditSettings(), scale: source.scale(forLongEdge: longEdge))
        else { return nil }
        f.extendedDynamicRangeAmount = 0
        guard let unmetered = f.outputImage else { return nil }
        f.exposure = Float(stops(unmetered))
        guard let metered = f.outputImage else { return nil }
        let image = patches.isEmpty ? metered : RemovalPatches.applyMatched(metered, patches: patches)
        return EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: SRGB.space)
    }

    /// Stops that bring `image`'s log-average luminance to `target`, within `range`.
    static func stops(_ image: CIImage) -> Double {
        guard let logLuma = logLuma?.apply(extent: image.extent, arguments: [image]) else { return 0 }
        let average = logLuma.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)])
        let px = EditRenderer.rgbaFloats(average, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), colorSpace: nil)
        return min(max(log2(target) - Double(px[0]), range.lowerBound), range.upperBound)
    }

    private static let logLuma = MetalKernels.colorKernels(logLumaSource, label: "Scene model input")["smiLogLuma"]

    static let logLumaSource = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    [[stitchable]] float4 smiLogLuma(coreimage::sample_t px) {
        float y = dot(px.rgb, float3(0.2126, 0.7152, 0.0722));
        float l = log2(max(y, 1.0 / 4096.0));
        return float4(l, l, l, 1);
    }
    """
}
