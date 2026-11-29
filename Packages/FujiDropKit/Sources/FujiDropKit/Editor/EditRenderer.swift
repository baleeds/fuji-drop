import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Renders an `EditSettings` from a RAW file (RAF, or one of our DNGs) with Apple's RAW
/// pipeline, the same way for the live preview and the saved photo:
///
/// 1. RAW decode (`CIRAWFilter`): exposure and white balance, highlight headroom kept
///    (`extendedDynamicRangeAmount = 1`; below white it matches Apple's default render).
/// 2. `finish`: tone curve (`ToneCurve`), vibrance, saturation, straighten, crop. All global,
///    so a 1290 px preview and the 16 MP output match.
///
/// Decoding takes ~50 ms at screen size on an iPhone 16 and the rest 2–4 ms (spike check 5),
/// so the editor decodes once and reruns `finish` per slider change, approximating exposure and
/// white-balance changes (`approximate`) until it decodes again.
public enum EditRenderer {
    public enum RenderError: LocalizedError {
        case cannotDecode(String)
        case cannotWrite(String)

        public var errorDescription: String? {
            switch self {
            case .cannotDecode(let f): return "Core Image could not decode \(f)"
            case .cannotWrite(let f): return "Could not write \(f)"
            }
        }
    }

    /// Half-float working format so the tone curve doesn't band. Shared: contexts are costly.
    nonisolated(unsafe) public static let context = CIContext(options: [
        .cacheIntermediates: false,
        .workingFormat: CIFormat.RGBAh,
    ])
    public static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!
    public static let linearSRGB = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    /// What the editor needs to know about a RAW before rendering it.
    public struct Source: Sendable {
        public let url: URL
        /// Full-resolution output size, upright.
        public let size: CGSize
        public let asShotTemperature: Double
        public let asShotTint: Double

        public init(url: URL) throws {
            guard let f = CIRAWFilter(imageURL: url), let image = f.outputImage else {
                throw RenderError.cannotDecode(url.lastPathComponent)
            }
            self.url = url
            size = image.extent.size
            asShotTemperature = Double(f.neutralTemperature)
            asShotTint = Double(f.neutralTint)
        }
    }

    // MARK: Pipeline

    /// Step 1: the RAW decode at `scale` (1 = full resolution).
    public static func decode(_ source: Source, settings: EditSettings, scale: Double = 1) throws -> CIImage {
        guard let f = CIRAWFilter(imageURL: source.url) else { throw RenderError.cannotDecode(source.url.lastPathComponent) }
        f.scaleFactor = Float(min(1, max(scale, 0.01)))
        f.extendedDynamicRangeAmount = 1
        f.exposure = Float(settings.baseExposure + settings.exposure)
        f.neutralTemperature = Float(settings.temperature ?? source.asShotTemperature)
        f.neutralTint = Float(settings.tint ?? source.asShotTint)
        guard let image = f.outputImage else { throw RenderError.cannotDecode(source.url.lastPathComponent) }
        return image
    }

    /// Stands in for re-decoding while exposure or white balance are being dragged: `decoded`
    /// was made with `old`; returns roughly what decoding with `new` would give.
    public static func approximate(_ decoded: CIImage, decodedWith old: EditSettings, as new: EditSettings,
                                   source: Source) -> CIImage {
        var image = decoded
        let stops = (new.baseExposure + new.exposure) - (old.baseExposure + old.exposure)
        if abs(stops) > 0.001 {
            image = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: stops])
        }
        let oldT = old.temperature ?? source.asShotTemperature, oldTint = old.tint ?? source.asShotTint
        let newT = new.temperature ?? source.asShotTemperature, newTint = new.tint ?? source.asShotTint
        if abs(oldT - newT) > 1 || abs(oldTint - newTint) > 0.1 {
            let wb = CIFilter.temperatureAndTint()
            wb.inputImage = image
            wb.neutral = CIVector(x: CGFloat(newT), y: CGFloat(newTint))
            wb.targetNeutral = CIVector(x: CGFloat(oldT), y: CGFloat(oldTint))
            image = wb.outputImage ?? image
        }
        return image
    }

    /// Step 2: dehaze, tone (global curve, local highlights/shadows, smart contrast), colour and
    /// geometry. `analysis` (from `EditAnalysis.analyze`) is needed for smart contrast, dehaze
    /// and local tone; without it those are skipped.
    public static func finish(_ decoded: CIImage, settings s: EditSettings, analysis: EditAnalysis? = nil) -> CIImage {
        var image = decoded
        if let analysis, abs(s.dehaze) > 0.001 {
            image = dehaze(image, amount: s.dehaze, analysis: analysis)
        }
        // The guide for laying the small maps over the image: before the tone changes.
        let guide = image
        let curve = ToneCurve(s, peak: analysis?.peak)
        if !curve.isIdentity {
            image = applyCurve(curve.samples(), to: image)
        }
        if let analysis, s.usesLocalTone, abs(s.highlights) > 0.001 || abs(s.shadows) > 0.001 {
            image = localTone(image, guide: guide, global: curve, highlights: s.highlights, shadows: s.shadows,
                              analysis: analysis)
        }
        if let people = analysis?.people {
            if s.usesPeopleTone { image = peopleTone(image, guide: guide, settings: s, curve: curve, people: people) }
            if s.usesSkin { image = skinColour(image, guide: guide, settings: s, people: people) }
        }
        if let analysis, s.smartContrast > 0.001 {
            image = applyCurve(analysis.smartContrastSamples(amount: s.smartContrast, tone: curve), to: image)
        }
        if abs(s.vibrance) > 0.001 {
            image = image.applyingFilter("CIVibrance", parameters: [kCIInputAmountKey: s.vibrance])
        }
        if abs(s.saturation) > 0.001 {
            image = image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + s.saturation])
        }
        return geometry(image, settings: s)
    }

    /// Per-channel curve over sRGB-encoded 0…`ToneCurve.maxValue` (extended range).
    static func applyCurve(_ samples: [Float], to image: CIImage) -> CIImage {
        let f = CIFilter.colorCurves()
        f.inputImage = image
        f.curvesData = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        f.curvesDomain = CIVector(x: 0, y: CGFloat(ToneCurve.maxValue))
        f.colorSpace = CGColorSpace(name: CGColorSpace.extendedSRGB)!
        return f.outputImage ?? image
    }

    /// A small grey map from the analysis, upsampled to `guide`'s size following its edges.
    static func upsample(_ map: CIImage, guide: CIImage) -> CIImage {
        guide.applyingFilter("CIEdgePreserveUpsampleFilter", parameters: [
            "inputSmallImage": map,
            "inputSpatialSigma": 3,
            "inputLumaSigma": 0.12,
        ]).cropped(to: guide.extent)
    }

    /// Dark-channel-prior dehaze: with haze map d and airlight A, transmission t = 1 − ω·d and
    /// the scene is J = (I − A)/t + A = I·g + A·(1 − g), g = 1/t. Negative amounts blend toward A.
    static func dehaze(_ image: CIImage, amount: Double, analysis: EditAnalysis) -> CIImage {
        let e = image.extent
        let a = analysis.airlight
        // Each pixel's own haze value (min over channels of colour / airlight) caps the smooth
        // map, so thin dark things against a hazy sky (twigs, wires) aren't treated as haze.
        let own = image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1 / a.x, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 1 / a.y, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 1 / a.z, w: 0),
        ]).applyingFilter("CIMinimumComponent")
        let haze = upsample(analysis.darkChannel, guide: image)
            .applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: own])
        let gain: CIImage
        if amount > 0 {
            let omega = 0.92 * min(amount, 1)
            // g(d) = 1 / max(1 − ω d, 0.35), in linear values: at most 2.9×, so noise and
            // the sky's own texture don't blow up.
            let samples: [Float] = (0..<256).flatMap { i -> [Float] in
                let d = Double(i) / 255
                let g = Float(1 / max(1 - omega * d, 0.35))
                return [g, g, g]
            }
            let f = CIFilter.colorCurves()
            f.inputImage = haze
            f.curvesData = samples.withUnsafeBufferPointer { Data(buffer: $0) }
            f.curvesDomain = CIVector(x: 0, y: 1)
            f.colorSpace = linearSRGB
            gain = f.outputImage ?? haze
        } else {
            // g = 1 − k·d: lowers contrast toward the haze colour where haze already is.
            let k = 0.6 * min(-amount, 1)
            gain = haze.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: -k, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: -k, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: -k, w: 0),
                "inputBiasVector": CIVector(x: 1, y: 1, z: 1, w: 0),
            ])
        }
        let scaled = gain.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: image])
        // A·(1 − g), per channel.
        let air = gain.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: -a.x, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: -a.y, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: -a.z, w: 0),
            "inputBiasVector": CIVector(x: a.x, y: a.y, z: a.z, w: 0),
        ])
        return air.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: scaled])
            .cropped(to: e).settingAlphaOne(in: e)
    }

    /// People Exposure and Contrast inside the person mask. The contrast pivots on the people's
    /// own mid-tone, carried through this edit's exposure and tone curve.
    static func peopleTone(_ image: CIImage, guide: CIImage, settings s: EditSettings, curve: ToneCurve,
                           people: PeopleMask) -> CIImage {
        var adjusted = image
        if abs(s.peopleExposure) > 0.001 {
            adjusted = adjusted.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: s.peopleExposure])
        }
        if abs(s.peopleContrast) > 0.001 {
            let mid = EditAnalysis.decode(people.personMidtone) * pow(2, s.exposure + s.peopleExposure)
            let pivot = curve.value(at: EditAnalysis.encode(mid))
            adjusted = applyCurve(PeopleMask.contrastSamples(amount: s.peopleContrast, pivot: pivot), to: adjusted)
        }
        return blend(adjusted, over: image, mask: upsample(people.person, guide: guide))
    }

    /// Skin Warmth, Saturation and Hue inside the skin mask.
    static func skinColour(_ image: CIImage, guide: CIImage, settings s: EditSettings, people: PeopleMask) -> CIImage {
        var adjusted = image
        if abs(s.skinWarmth) > 0.001 {
            // A target below the neutral warms.
            adjusted = adjusted.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500, y: 0),
                "inputTargetNeutral": CIVector(x: 6500 - 1500 * s.skinWarmth, y: 0),
            ])
        }
        if abs(s.skinSaturation) > 0.001 {
            adjusted = adjusted.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + 0.6 * s.skinSaturation])
        }
        if abs(s.skinHue) > 0.001 {
            // Positive turns toward yellow on the vectorscope; ±20° at the ends.
            adjusted = adjusted.applyingFilter("CIHueAdjust", parameters: [kCIInputAngleKey: 0.35 * s.skinHue])
        }
        return blend(adjusted, over: image, mask: upsample(people.skin, guide: guide))
    }

    static func blend(_ adjusted: CIImage, over base: CIImage, mask: CIImage) -> CIImage {
        adjusted.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: base, kCIInputMaskImageKey: mask])
            .cropped(to: base.extent)
    }

    /// The person and skin masks over a picture rendered from `settings` at `size` (for the
    /// editor's Show Mask): people in white, skin in a warm tint.
    public static func maskOverlay(_ people: PeopleMask, guide: CIImage) -> CIImage {
        let person = upsample(people.person, guide: guide)
        let skin = upsample(people.skin, guide: guide)
        let personTint = person.applyingFilter("CIColorMatrix", parameters: [
            "inputAVector": CIVector(x: 0.45, y: 0, z: 0, w: 0),
        ])
        let skinTint = skin.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0.45, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0.1, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 0.55, y: 0, z: 0, w: 0),
        ])
        return skinTint.premultiplyingAlpha().composited(over: personTint.premultiplyingAlpha())
    }

    /// Local highlights/shadows: each region's brightness (the analysis base layer, after the
    /// global curve) sets a gain (`ToneCurve.localStops`), and all its pixels are scaled by it,
    /// so detail within a region keeps its contrast.
    static func localTone(_ image: CIImage, guide: CIImage, global: ToneCurve, highlights: Double, shadows: Double,
                          analysis: EditAnalysis) -> CIImage {
        let base = upsample(analysis.base, guide: guide)
        // Gain as a function of the (pre-curve) base, sampled in sRGB-encoded terms so the
        // shadows get enough samples; the curve filter decodes its output back to linear, so
        // each sample is the encoded gain.
        let top = ToneCurve.maxValue
        let samples: [Float] = (0..<1024).flatMap { i -> [Float] in
            let v = Double(i) / 1023 * top
            let toned = max(global.value(at: v), 0)
            let gain = pow(2, ToneCurve.localStops(highlights: highlights, shadows: shadows, at: toned))
            let g = Float(EditAnalysis.encode(min(max(gain, 0.25), 4)))
            return [g, g, g]
        }
        let gainMap = applyCurve(samples, to: base)
        return gainMap.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: image])
            .cropped(to: image.extent).settingAlphaOne(in: image.extent)
    }

    /// Straighten (rotated and scaled to fill the frame, so no empty corners), then crop.
    public static func geometry(_ image: CIImage, settings s: EditSettings) -> CIImage {
        var image = image
        let extent = image.extent
        if abs(s.straighten) > 0.001 {
            let f = CIFilter.straighten()
            f.inputImage = image
            f.angle = Float(s.straighten * .pi / 180)
            image = (f.outputImage ?? image).cropped(to: extent)
        }
        let c = s.crop.clamped
        if !c.isFull {
            let e = image.extent
            let rect = CGRect(x: e.minX + c.x * e.width, y: e.minY + (1 - c.y - c.height) * e.height,
                              width: c.width * e.width, height: c.height * e.height).integral
            image = image.cropped(to: rect)
        }
        let e = image.extent
        return image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
    }

    /// The whole edit at `scale`. Measures the analysis when the edit needs one and none is
    /// given (or it was measured with other decode settings).
    public static func render(_ source: Source, settings: EditSettings, scale: Double = 1,
                              analysis: EditAnalysis? = nil) throws -> CIImage {
        let people = analysis?.people
        var analysis = analysis.flatMap { $0.matches(settings) ? $0 : nil }
        if analysis == nil, EditAnalysis.isNeeded(for: settings) {
            analysis = try EditAnalysis.analyze(source, settings: settings)
        }
        if settings.usesPeople, analysis?.people == nil {
            analysis?.people = people?.baseExposure == settings.baseExposure
                ? people : try PeopleMask.measure(source, baseExposure: settings.baseExposure)
        }
        return finish(try decode(source, settings: settings, scale: scale), settings: settings, analysis: analysis)
    }

    // MARK: Helpers

    /// Stops that make Apple's render as bright as the camera's JPEG (`reference`, any size),
    /// for `EditSettings.baseExposure` when an edit is first opened.
    public static func baseExposure(_ source: Source, matching reference: CGImage) -> Double {
        guard let f = CIRAWFilter(imageURL: source.url) else { return 0 }
        f.extendedDynamicRangeAmount = 1
        return Double(RAWRenderer.matchExposure(f, to: reference, passes: 3))
    }

    /// White balance that makes the area around `point` (normalized, top-left origin, in the
    /// decoded image before straighten/crop) neutral grey.
    ///
    /// A few Newton steps on small decodes, measuring the patch's log(R/G) and log(B/G) in
    /// linear light. (`CIRAWFilter.neutralLocation` was tried: on X-T1 files it doesn't make the
    /// point neutral under any coordinate convention.) Nil if the patch is too dark or clipped.
    public static func neutralWhiteBalance(_ source: Source, at point: CGPoint,
                                           settings: EditSettings) -> (temperature: Double, tint: Double)? {
        let scale = 512 / max(source.size.width, source.size.height)
        func ratios(_ t: Double, _ tint: Double) -> SIMD2<Double>? {
            var s = settings
            (s.temperature, s.tint) = (t, tint)
            guard let image = try? decode(source, settings: s, scale: scale) else { return nil }
            let e = image.extent
            let rect = CGRect(x: e.minX + point.x * e.width - 2, y: e.minY + (1 - point.y) * e.height - 2, width: 5, height: 5)
            var px = [Float](repeating: 0, count: 25 * 4)
            context.render(image, toBitmap: &px, rowBytes: 5 * 16, bounds: rect, format: .RGBAf, colorSpace: linearSRGB)
            var rgb = SIMD3<Double>(repeating: 0)
            for i in 0..<25 { rgb += SIMD3(Double(px[i * 4]), Double(px[i * 4 + 1]), Double(px[i * 4 + 2])) / 25 }
            guard rgb.min() > 0.002, rgb.max() < 0.98 else { return nil }
            return SIMD2(log(rgb.x / rgb.y), log(rgb.z / rgb.y))
        }
        var t = settings.temperature ?? source.asShotTemperature
        var tint = settings.tint ?? source.asShotTint
        guard var f = ratios(t, tint) else { return nil }
        // Finite-difference Jacobian once (kelvin steps scale with temperature), then Broyden
        // updates: one decode per step.
        let dt = t * 0.04, dtint = 4.0
        guard let ft = ratios(t + dt, tint), let fi = ratios(t, tint + dtint) else { return nil }
        var (a, b) = ((ft.x - f.x) / dt, (fi.x - f.x) / dtint)
        var (c, d) = ((ft.y - f.y) / dt, (fi.y - f.y) / dtint)
        for _ in 0..<8 {
            if abs(f.x) < 0.004, abs(f.y) < 0.004 { break }
            let det = a * d - b * c
            guard abs(det) > 1e-12 else { return nil }
            var stepT = (-f.x * d + f.y * b) / det
            var stepTint = (f.x * c - f.y * a) / det
            stepT = min(max(stepT, -t * 0.5), t * 0.5)
            stepTint = min(max(stepTint, -60), 60)
            let newT = min(max(t + stepT, 2000), 50000), newTint = min(max(tint + stepTint, -150), 150)
            guard let nf = ratios(newT, newTint) else { return nil }
            // Broyden: J += (Δf − J·Δx) Δxᵀ / |Δx|², with tint scaled to kelvin-ish units.
            let sx = newT - t, sy = newTint - tint
            let w = (t * 0.01) * (t * 0.01)
            let norm = sx * sx + sy * sy * w
            if norm > 0 {
                let rx = (nf.x - f.x) - (a * sx + b * sy), ry = (nf.y - f.y) - (c * sx + d * sy)
                a += rx * sx / norm
                b += rx * sy * w / norm
                c += ry * sx / norm
                d += ry * sy * w / norm
            }
            (t, tint, f) = (newT, newTint, nf)
        }
        return (t, tint)
    }

    /// Renders `image` (or an already-finished CIImage) to an 8-bit Display P3 CGImage for the screen.
    public static func cgImage(_ image: CIImage) -> CGImage? {
        context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: displayP3)
    }

    /// Renders the full-resolution edit as a 10-bit Display P3 HEIC carrying `source`'s EXIF,
    /// TIFF and GPS metadata, orientation 1.
    public static func writeHEIC(_ source: Source, settings: EditSettings, to out: URL, quality: Double = 0.9) throws {
        let image = try render(source, settings: settings).settingProperties(metadata(from: source.url))
        try? FileManager.default.removeItem(at: out)
        do {
            try context.writeHEIF10Representation(
                of: image, to: out, colorSpace: displayP3,
                options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality])
        } catch {
            throw RenderError.cannotWrite("\(out.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// 8-bit Display P3 JPEG of the full edit, for when Photos won't take HEIC.
    public static func writeJPEG(_ source: Source, settings: EditSettings, to out: URL, quality: Double = 0.92) throws {
        let image = try render(source, settings: settings)
        guard let cg = cgImage(image) else { throw RenderError.cannotWrite(out.lastPathComponent) }
        try RAWRenderer.writeJPEG(cg, metadataFrom: source.url, to: out, quality: quality)
    }

    static func metadata(from url: URL) -> [AnyHashable: Any] {
        var props: [CFString: Any] = [:]
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            for key in [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary,
                        kCGImagePropertyGPSDictionary, kCGImagePropertyExifAuxDictionary] {
                if let value = p[key] { props[key] = value }
            }
        }
        props[kCGImagePropertyOrientation] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            props[kCGImagePropertyTIFFDictionary] = tiff
        }
        return props
    }
}
