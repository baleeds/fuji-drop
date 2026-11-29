import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Renders an `EditSettings` from a RAW file (RAF, or one of our DNGs) with Apple's RAW
/// pipeline, the same way for the live preview and the saved photo:
///
/// 1. RAW decode (`CIRAWFilter`): exposure, white balance and (RAFs) noise reduction and
///    sharpening, highlight headroom kept (`extendedDynamicRangeAmount = 1`; below white it
///    matches Apple's default render).
/// 2. `finish`: dehaze, tone curve, local highlights/shadows, scene masks (sky, greenery,
///    water, people, skin), smart contrast, film look, colour, halation, grain, straighten, crop, vignette. Global, or driven by maps
///    measured at a fixed size (`EditAnalysis`, `EditMasks`), so the 1500 px preview and the
///    16 MP output match.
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
        /// Core Image offers noise reduction and sharpening for this file: RAFs yes, our linear
        /// DNGs (single saves, merges) no.
        public let hasNoiseControls: Bool
        /// From EXIF, for the starting noise reduction (`NoiseTuning`).
        public let iso: Double?

        public init(url: URL) throws {
            guard let f = CIRAWFilter(imageURL: url), let image = f.outputImage else {
                throw RenderError.cannotDecode(url.lastPathComponent)
            }
            self.url = url
            size = image.extent.size
            asShotTemperature = Double(f.neutralTemperature)
            asShotTint = Double(f.neutralTint)
            hasNoiseControls = f.isLuminanceNoiseReductionSupported || f.isColorNoiseReductionSupported
                || f.isSharpnessSupported
            iso = Exposure(contentsOf: url)?.iso
        }
    }

}

extension EditRenderer.Source {
    /// White balance as a mired offset from this file's as-shot (positive: warmer), so it
    /// carries over between files that read as-shot differently. Kept within 2000–50000 K.
    public func kelvin(miredOffset: Double) -> Double {
        min(max(1e6 / max(1e6 / asShotTemperature - miredOffset, 20), 2000), 50000)
    }

    public func miredOffset(of kelvin: Double) -> Double {
        1e6 / asShotTemperature - 1e6 / kelvin
    }
}

extension EditRenderer {
    // MARK: Pipeline

    /// Step 1: the RAW decode at `scale` (1 = full resolution).
    public static func decode(_ source: Source, settings: EditSettings, scale: Double = 1) throws -> CIImage {
        guard let f = CIRAWFilter(imageURL: source.url) else { throw RenderError.cannotDecode(source.url.lastPathComponent) }
        f.scaleFactor = Float(min(1, max(scale, 0.01)))
        f.extendedDynamicRangeAmount = 1
        f.exposure = Float(settings.baseExposure + settings.exposure)
        f.neutralTemperature = Float(settings.temperature ?? source.asShotTemperature)
        f.neutralTint = Float(settings.tint ?? source.asShotTint)
        if let n = settings.noise { f.apply(n) }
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

    /// Step 2: dehaze, tone (global curve, local highlights/shadows, smart contrast), masks,
    /// colour and geometry. `analysis` (from `EditAnalysis.analyze`) is needed for smart
    /// contrast, dehaze, local tone and the exposure shoulder's white point, `masks` for the
    /// Masks tool; without them those are skipped.
    public static func finish(_ decoded: CIImage, settings s: EditSettings, analysis: EditAnalysis? = nil,
                              masks: EditMasks? = nil) -> CIImage {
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
        if let masks, s.usesMasks {
            image = maskAdjust(image, guide: guide, settings: s, curve: curve, masks: masks)
        }
        if let analysis, s.smartContrast > 0.001 {
            image = applyCurve(analysis.smartContrastSamples(amount: s.smartContrast, tone: curve), to: image)
        }
        // After tone and masks (the look styles the finished tones), before Vibrance and
        // Saturation (so those still adjust the look's colour).
        if s.customLook != nil || s.look != nil {
            // Where the brightest value present lands after the tone curve, for the look's shoulder.
            let white = curve.value(at: SRGB.encode(min(analysis?.peak ?? 1.6 * pow(2, s.exposure), 16)))
            if let ref = s.customLook {
                if let lut = CustomLooks.shared.lut(ref.id) {
                    image = lut.apply(to: image, amount: s.lookAmount, white: white)
                }
            } else if let look = s.look {
                image = look.apply(to: image, amount: s.lookAmount, white: white)
            }
        }
        if abs(s.vibrance) > 0.001 {
            image = image.applyingFilter("CIVibrance", parameters: [kCIInputAmountKey: s.vibrance])
        }
        if abs(s.saturation) > 0.001 {
            image = image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + s.saturation])
        }
        // Last, on the finished tones, and before straighten and crop so its size is a fraction
        // of the whole frame at every render scale.
        if s.halation > 0.001 {
            image = FilmOptics.halation(image, amount: s.halation)
        }
        if s.grain > 0.001 {
            // A little colour in the grain, unless the picture is black and white.
            let mono = s.customLook == nil && s.look?.isMonochrome == true
            image = FilmGrain.apply(to: image, amount: s.grain, size: s.grainSize, colour: mono ? 0 : 0.3)
        }
        // After the crop, so the corners are the picture's corners.
        return FilmOptics.vignette(geometry(image, settings: s), amount: s.vignette)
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
        let own = channelMatrix(image, scale: 1 / a).applyingFilter("CIMinimumComponent")
        let haze = upsample(analysis.darkChannel, guide: image)
            .applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: own])
        let gain: CIImage
        if amount > 0 {
            let omega = 0.92 * min(amount, 1)
            // g(d) = 1 / max(1 − ω d, 0.35), in linear values: at most 2.9×, so noise and
            // the sky's own texture don't blow up.
            let samples = curveSamples(count: 256, domain: 1) { d in 1 / max(1 - omega * d, 0.35) }
            gain = applyCurve(samples, to: haze, domain: 1, colorSpace: linearSRGB)
        } else {
            // g = 1 − k·d: lowers contrast toward the haze colour where haze already is.
            let k = 0.6 * min(-amount, 1)
            gain = channelMatrix(haze, scale: SIMD3(repeating: -k), bias: SIMD3(repeating: 1))
        }
        let scaled = gain.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: image])
        // A·(1 − g), per channel.
        let air = channelMatrix(gain, scale: -a, bias: a)
        return air.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: scaled])
            .cropped(to: e).settingAlphaOne(in: e)
    }

    /// Each region's adjustments inside its mask, in `MaskRegion` order (scene regions, then
    /// people on top).
    static func maskAdjust(_ image: CIImage, guide: CIImage, settings s: EditSettings, curve: ToneCurve,
                           masks: EditMasks) -> CIImage {
        let layers = MaskLayers(masks: masks, guide: guide)
        var out = image
        for region in s.masksInUse {
            guard let mask = layers.mask(region) else { continue }
            let a = s[region]
            var adjusted = out
            if region.hasTone, a.usesTone {
                adjusted = tone(adjusted, exposure: a.exposure, contrast: a.contrast,
                                tones: masks.tones(region), settings: s, curve: curve)
            }
            if region.hasColour, a.usesColour {
                adjusted = colour(adjusted, warmth: a.warmth, saturation: a.saturation, hue: a.hue)
            }
            out = blend(adjusted, over: out, mask: mask)
        }
        return out
    }

    /// Region masks laid over one picture along its edges. The person mask is upsampled once and
    /// shared: it's a region itself, and it's taken out of every scene region (Vision's mask is
    /// far finer than the scene model's), so sky edits don't touch someone against the sky.
    struct MaskLayers {
        let masks: EditMasks
        let guide: CIImage
        let person: CIImage?

        init(masks: EditMasks, guide: CIImage) {
            self.masks = masks
            self.guide = guide
            person = masks.people.map { EditRenderer.upsample($0.person, guide: guide) }
        }

        func mask(_ region: MaskRegion) -> CIImage? {
            guard masks.has(region) else { return nil }
            switch region {
            case .person: return person
            case .skin: return masks.people.map { EditRenderer.upsample($0.skin, guide: guide) }
            default:
                guard let group = region.sceneGroup, let map = masks.scene?.maps[group] else { return nil }
                let mask = EditRenderer.upsample(map, guide: guide)
                guard let person else { return mask }
                return mask.applyingFilter("CIMultiplyCompositing", parameters: [
                    kCIInputBackgroundImageKey: person.applyingFilter("CIColorInvert"),
                ]).cropped(to: guide.extent)
            }
        }
    }

    /// A region's mask at `guide`'s size (for Show Mask). Nil if the region wasn't found.
    public static func maskImage(_ region: MaskRegion, masks: EditMasks, guide: CIImage) -> CIImage? {
        MaskLayers(masks: masks, guide: guide).mask(region)
    }

    /// Exposure, then contrast from the region's own tones (`tones`, from the fixed decode),
    /// carried through this edit's exposure and tone curve and then the region's exposure
    /// (applied after the curve, so it moves them in linear light).
    ///
    /// Raising contrast is Smart Contrast on the region's histogram (version 5 and later): the
    /// tones crowded together in it spread apart, whatever range they sit in. Lowering it (and
    /// raising it in earlier edits) bends an S-curve around the region's mid-tone.
    static func tone(_ image: CIImage, exposure: Double, contrast: Double, tones: RegionTones,
                     settings s: EditSettings, curve: ToneCurve) -> CIImage {
        var adjusted = image
        if abs(exposure) > 0.001 {
            adjusted = adjusted.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: exposure])
        }
        guard abs(contrast) > 0.001 else { return adjusted }
        // A fixed-decode tone to where it is now.
        func now(_ v: Double) -> Double {
            let mid = curve.value(at: SRGB.encode(SRGB.decode(v) * pow(2, s.exposure)))
            return SRGB.encode(SRGB.decode(mid) * pow(2, exposure))
        }
        let samples = contrast > 0 && s.usesSmartMaskContrast
            ? EditAnalysis.smartContrastSamples(histogram: tones.histogram, over: 1, amount: contrast, map: now)
            : PeopleMask.contrastSamples(amount: contrast, pivot: now(tones.midtone))
        return applyCurve(samples, to: adjusted)
    }

    /// Warmth, saturation and hue, −1…1 each.
    static func colour(_ image: CIImage, warmth: Double, saturation: Double, hue: Double) -> CIImage {
        var adjusted = image
        if abs(warmth) > 0.001 {
            // A target below the neutral warms.
            adjusted = adjusted.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500, y: 0),
                "inputTargetNeutral": CIVector(x: 6500 - 1500 * warmth, y: 0),
            ])
        }
        if abs(saturation) > 0.001 {
            adjusted = adjusted.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + 0.6 * saturation])
        }
        if abs(hue) > 0.001 {
            // Positive turns skin toward yellow on the vectorscope; ±20° at the ends.
            adjusted = adjusted.applyingFilter("CIHueAdjust", parameters: [kCIInputAngleKey: 0.35 * hue])
        }
        return adjusted
    }

    static func blend(_ adjusted: CIImage, over base: CIImage, mask: CIImage) -> CIImage {
        adjusted.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: base, kCIInputMaskImageKey: mask])
            .cropped(to: base.extent)
    }

    /// A full-size mask (`maskImage`) as a translucent tint, for Show Mask.
    public static func maskOverlay(_ mask: CIImage, red: Double, green: Double, blue: Double, alpha: Double) -> CIImage {
        mask.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: red, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: green, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: blue, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: alpha, y: 0, z: 0, w: 0),
        ]).premultiplyingAlpha()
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
        let samples = curveSamples { v in
            let toned = max(global.value(at: v), 0)
            let gain = pow(2, ToneCurve.localStops(highlights: highlights, shadows: shadows, at: toned))
            return SRGB.encode(min(max(gain, 0.25), 4))
        }
        let gainMap = applyCurve(samples, to: base)
        return gainMap.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: image])
            .cropped(to: image.extent).settingAlphaOne(in: image.extent)
    }

    /// Straighten, then crop.
    public static func geometry(_ image: CIImage, settings s: EditSettings) -> CIImage {
        var image = image
        let extent = image.extent
        if abs(s.straighten) > 0.001 {
            image = image.transformed(by: straightenTransform(extent: extent, degrees: s.straighten)).cropped(to: extent)
        }
        let c = s.crop.clamped
        if !c.isFull {
            image = image.cropped(to: c.rect.denormalized(in: image.extent).integral)
        }
        let e = image.extent
        return image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
    }

    /// Straighten: rotation about the centre (positive turns the picture counter-clockwise),
    /// scaled up just enough to fill the frame, so there are no empty corners.
    public static func straightenTransform(extent e: CGRect, degrees: Double) -> CGAffineTransform {
        let a = degrees * .pi / 180
        let fill = abs(cos(a)) + abs(sin(a)) * max(e.width / e.height, e.height / e.width)
        return CGAffineTransform(translationX: e.midX, y: e.midY)
            .rotated(by: a).scaledBy(x: fill, y: fill).translatedBy(x: -e.midX, y: -e.midY)
    }

    /// The point in the decoded picture (normalized, top-left origin) that shows at `point` in
    /// the finished one: undoes the crop (when `cropShown`) and the straighten.
    public static func decodedPoint(_ point: CGPoint, settings s: EditSettings, size: CGSize,
                                    cropShown: Bool) -> CGPoint {
        var p = point
        if cropShown {
            let c = s.crop.clamped
            p = CGPoint(x: c.x + p.x * c.width, y: c.y + p.y * c.height)
        }
        guard abs(s.straighten) > 0.001, size.width > 0, size.height > 0 else { return p }
        let e = CGRect(origin: .zero, size: size)
        let back = CGPoint(x: p.x * size.width, y: (1 - p.y) * size.height)
            .applying(straightenTransform(extent: e, degrees: s.straighten).inverted())
        return CGPoint(x: back.x / size.width, y: 1 - back.y / size.height)
    }

    /// The whole edit at `scale`. Measures what the edit needs that isn't given (or was measured
    /// for other settings): the analysis per decode, the masks per base exposure.
    public static func render(_ source: Source, settings: EditSettings, scale: Double = 1,
                              analysis: EditAnalysis? = nil, masks: EditMasks? = nil) throws -> CIImage {
        var analysis = analysis.flatMap { $0.matches(settings) ? $0 : nil }
        if analysis == nil, EditAnalysis.isNeeded(for: settings) {
            analysis = try EditAnalysis.analyze(source, settings: settings)
        }
        var masks = masks.flatMap { $0.baseExposure == settings.baseExposure ? $0 : nil }
        // Given masks measured without the scene don't do for scene edits.
        if settings.usesScene, masks?.scene == nil, masks?.sceneError == nil { masks = nil }
        if masks == nil, settings.usesMasks {
            masks = try EditMasks.measure(source, baseExposure: settings.baseExposure, scene: settings.usesScene)
        }
        return finish(try decode(source, settings: settings, scale: scale), settings: settings,
                      analysis: analysis, masks: masks)
    }

    // MARK: Helpers

    /// Stops that make Apple's render as bright as the camera's JPEG (`reference`, any size),
    /// for `EditSettings.baseExposure` when an edit is first opened.
    public static func baseExposure(_ source: Source, matching reference: CGImage) -> Double {
        guard let f = CIRAWFilter(imageURL: source.url) else { return 0 }
        f.extendedDynamicRangeAmount = 1
        // Draft decoding measures our own DNGs (merged HDR) differently; it's fine for RAF.
        let draft = source.url.pathExtension.lowercased() != "dng"
        return Double(RAWRenderer.matchExposure(f, to: reference, passes: 3, draft: draft))
    }

    /// White balance that makes the area around `point` (normalized, top-left origin, in the
    /// decoded image before straighten/crop) neutral grey.
    ///
    /// A few Newton steps on small decodes, measuring the patch's log(R/G) and log(B/G) in
    /// linear light. (`CIRAWFilter.neutralLocation` was tried: on X-T1 files it doesn't make the
    /// point neutral under any coordinate convention.) Nil if the patch is too dark or clipped.
    public static func neutralWhiteBalance(_ source: Source, at point: CGPoint,
                                           settings: EditSettings) -> (temperature: Double, tint: Double)? {
        let scale = source.scale(forLongEdge: 512)
        func ratios(_ t: Double, _ tint: Double) -> SIMD2<Double>? {
            var s = settings
            (s.temperature, s.tint) = (t, tint)
            guard let image = try? decode(source, settings: s, scale: scale) else { return nil }
            let centre = CGRect(origin: point, size: .zero).denormalized(in: image.extent).origin
            let px = rgbaFloats(image, bounds: CGRect(x: centre.x - 2, y: centre.y - 2, width: 5, height: 5),
                                colorSpace: linearSRGB)
            var rgb = SIMD3<Double>(repeating: 0)
            for i in 0..<25 {
                // Spelled out: the one-line form times out Xcode 26.6's type checker.
                let r = Double(px[i * 4]), g = Double(px[i * 4 + 1]), b = Double(px[i * 4 + 2])
                rgb += SIMD3<Double>(r, g, b) / 25.0
            }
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
        let image = try render(source, settings: settings).settingProperties(RAWRenderer.outputProperties(from: source.url))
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

}
