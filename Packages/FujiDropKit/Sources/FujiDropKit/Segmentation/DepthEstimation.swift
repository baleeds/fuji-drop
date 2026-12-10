#if canImport(CoreML)
import CoreImage
import CoreML
import CoreVideo
import Foundation

/// The photo's depth for Lens Blur (docs/depth-spike.md, docs/BOKEH-PLAN.md "Depth"): Depth
/// Anything V2 Small, Apple's Core ML conversion (INT8 weights, 24 MB; tools/depth). One fixed
/// input, 518 × 392: a portrait picture is turned to landscape, and the picture stretched to fit
/// (as the model card's evaluation stretches 4:3). About 25 ms on an iPhone 16's Neural Engine,
/// +40 MB while loaded; its first load after an install takes seconds (`warmUp`).
///
/// The depth is relative inverse depth (larger: nearer), up to an unknown scale and offset:
/// stretched to 0…1 per photo (`depth`), so only differences in it mean anything. Synchronous:
/// call from a background queue.
public enum DepthEstimation {
    static let inputWidth = 518, inputHeight = 392

    static let model = GatedModel("DepthAnything", computeUnits: .cpuAndNeuralEngine)

    /// Loads the model in the background once for each version of it, so the first photo after
    /// an install doesn't wait seconds for the Neural Engine's compile.
    public static func warmUp() {
        let key = "DepthEstimation.warmed", version = BundledModel.fingerprint("DepthAnything")
        guard UserDefaults.standard.string(forKey: key) != version else { return }
        DispatchQueue.global(qos: .utility).async {
            model.warmUp()
            UserDefaults.standard.set(version, forKey: key)
        }
    }

    /// The depth of `picture` (sRGB-encoded, as `EditRenderer.maskGuide` makes it), 0…1 (the
    /// photo's farthest to its nearest), at the model's size in the picture's orientation
    /// (518 × 392, or 392 × 518 for a portrait one), at the origin, 8-bit.
    public static func depth(of picture: CIImage) throws -> CIImage {
        let e = picture.extent
        guard !e.isEmpty, !e.isInfinite else { throw DepthError.badInput }
        let portrait = e.height > e.width
        var image = picture.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        if portrait { image = image.oriented(.right) }
        let r = image.extent
        image = image.transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(inputWidth) / r.width, y: CGFloat(inputHeight) / r.height))
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, inputWidth, inputHeight, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        guard let buffer = made else { throw DepthError.badInput }
        // The picture's values as they are (already sRGB-encoded): no colour management.
        raw.render(image, to: buffer, bounds: CGRect(x: 0, y: 0, width: inputWidth, height: inputHeight), colorSpace: nil)
        let result = try model.predict { _ in
            try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: buffer)])
        }
        guard let out = result.featureValue(for: "depth")?.imageBufferValue else { throw DepthError.badOutput }
        var depth = CIImage(cvPixelBuffer: out, options: [.colorSpace: NSNull()])
        if portrait { depth = depth.oriented(.left) }
        let d = depth.extent
        depth = depth.transformed(by: CGAffineTransform(translationX: -d.minX, y: -d.minY))
        // Stretched to 0…1: the model's range is its own, per picture.
        let w = Int(depth.extent.width), h = Int(depth.extent.height)
        let px = EditRenderer.rgbaFloats(depth, bounds: depth.extent, colorSpace: nil)
        let values = (0..<(w * h)).map { px[$0 * 4] }
        guard let lo = values.min(), let hi = values.max(), hi > lo, lo.isFinite, hi.isFinite else { throw DepthError.badOutput }
        let normal = values.map { ($0 - lo) / (hi - lo) }
        guard let eight = MaskPlane.eightBit(EditRenderer.lumaImage(normal, width: w, height: h)) else { throw DepthError.badOutput }
        return eight.image
    }

    enum DepthError: Error { case badInput, badOutput }

    private static let raw = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
}
#endif
