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
/// A film edit (`EditSettings.stock` set; `docs/FILM-PLAN.md`) decodes scene-linear instead and
/// finishes through its film stock (`filmFinish`).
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

        /// Stops the camera underexposed the RAW for its DR mode (DR100/200/400: 0/1/2), from a
        /// RAF's MakerNote (read from the file each time); 0 for our DNGs (merges normalise
        /// brightness) and unknown files.
        public var dynamicRangeStops: Double { FujiMakerNote(raf: url)?.dynamicRangeStops ?? 0 }

        /// A new film edit's base exposure (`docs/FILM-PLAN.md` M3): Standard's exposure constant
        /// plus the frame's DR stops, whatever the stock (each stock's header makes it as bright as
        /// Standard at the same exposure). Deterministic: no image matching.
        public var filmBaseExposure: Double { StockLibrary.startExposure + dynamicRangeStops }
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

    /// Step 1: the RAW decode at `scale` (1 = full resolution): Apple's render, or for a film
    /// edit the linear decode (`decodeLinear`). Everything that measures a decode (the editor's
    /// preview, `EditAnalysis`) goes through here, so it measures what the render uses.
    public static func decode(_ source: Source, settings: EditSettings, scale: Double = 1) throws -> CIImage {
        if settings.usesFilm { return try decodeLinear(source, settings: settings, scale: scale) }
        let f = try rawFilter(source, settings: settings, scale: scale)
        guard let image = f.outputImage else { throw RenderError.cannotDecode(source.url.lastPathComponent) }
        return image
    }

    /// `CIRAWFilter` for `source` with the edit's exposure, white balance and noise reduction,
    /// highlight headroom kept, at `scale`.
    private static func rawFilter(_ source: Source, settings: EditSettings, scale: Double) throws -> CIRAWFilter {
        guard let f = CIRAWFilter(imageURL: source.url) else { throw RenderError.cannotDecode(source.url.lastPathComponent) }
        f.scaleFactor = Float(min(1, max(scale, 0.01)))
        f.extendedDynamicRangeAmount = 1
        f.exposure = Float(settings.baseExposure + settings.exposure)
        f.neutralTemperature = Float(settings.temperature ?? source.asShotTemperature)
        f.neutralTint = Float(settings.tint ?? source.asShotTint)
        if let n = settings.noise { f.apply(n) }
        return f
    }

    /// The film engine's RAW decode (`docs/FILM-PLAN.md`): scene-linear light, as `decode`
    /// (white balance, noise reduction, exposure, headroom) but with every Apple tone step off,
    /// so the film stock does all the tone mapping:
    /// - `boostAmount 0`: no global tone curve;
    /// - `localToneMapAmount 0`: no local tone mapping;
    /// - `shadowBias 0`: no extra black subtracted. Core Image's default (3 on X-T1 RAFs)
    ///   removes about 20/48/25 raw levels (R/G/B) beyond the RAF's black level, which darkens
    ///   the deepest shadows by up to several stops; at 0 the decode matches the raw values
    ///   (black level subtracted) to within ~0.05 stop down to 8 levels of 16383.
    /// Values below zero (sensor noise around black) are kept.
    public static func decodeLinear(_ source: Source, settings: EditSettings, scale: Double = 1) throws -> CIImage {
        let f = try rawFilter(source, settings: settings, scale: scale)
        f.boostAmount = 0
        f.localToneMapAmount = 0
        f.shadowBias = 0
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
        finishWithGuide(decoded, settings: s, analysis: analysis, masks: masks).picture
    }

    /// `finish`, and what the masks were laid over (Show Mask lays its tint over the same, so it
    /// lines up with what the masks change): the decode, or for a film edit its light
    /// sRGB-encoded (kept as an intermediate when `keepGuide`).
    public static func finishWithGuide(_ decoded: CIImage, settings s: EditSettings, analysis: EditAnalysis? = nil,
                                       masks: EditMasks? = nil, keepGuide: Bool = false) -> (picture: CIImage, guide: CIImage) {
        if s.usesFilm { return filmFinish(decoded, settings: s, analysis: analysis, masks: masks, keepGuide: keepGuide) }
        return (classicFinish(decoded, settings: s, analysis: analysis, masks: masks), decoded)
    }

    static func classicFinish(_ decoded: CIImage, settings s: EditSettings, analysis: EditAnalysis?, masks: EditMasks?) -> CIImage {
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
        image = masksAndFaces(image, guide: guide, settings: s, curve: curve, masks: masks)
        if let analysis, s.smartContrast > 0.001 {
            image = applyCurve(analysis.smartContrastSamples(amount: s.smartContrast, tone: curve), to: image)
        }
        // After tone and masks (the look styles the finished tones), before Vibrance and
        // Saturation (so those still adjust the look's colour).
        let lookTable = s.lookAmount > 0.001 ? s.look?.table : nil
        if let lookTable {
            // Where the brightest value present lands after the tone curve, for the look's shoulder.
            let white = curve.value(at: SRGB.encode(ToneCurve.estimatedPeak(analysis?.peak, exposure: s.exposure)))
            image = lookTable.apply(to: image, amount: s.lookAmount, white: white)
        }
        return colourAndEffects(image, settings: s, monochrome: lookTable?.isMonochrome ?? false)
    }

    /// The film engine's step 2 (`docs/FILM-PLAN.md`): `decoded` is scene-linear light with the
    /// exposure in it (`decodeLinear`). On the light: dehaze, Highlights and Shadows, the masks'
    /// exposure and contrast (`FilmLight`), so they move light along the stock's curve. Then the
    /// stock with Contrast, mixed with Standard by Intensity; Whites and Blacks as paper levels;
    /// an imported table for a custom stock (`StockChoice.custom`); the masks' colour and Face
    /// Enhance on the picture; colour, effects and geometry as in the classic path. Smart
    /// Contrast and the built-in looks don't apply.
    ///
    /// The maps (local tone, masks, faces) are laid over the light sRGB-encoded, the guide:
    /// display-like contrast, as `upsample`'s edge test expects (linear light has almost none in
    /// the shadows, so maps would bleed across dark edges). Kept as an intermediate when used.
    static func filmFinish(_ decoded: CIImage, settings s: EditSettings, analysis: EditAnalysis?,
                           masks: EditMasks?, keepGuide: Bool = false) -> (picture: CIImage, guide: CIImage) {
        var light = decoded
        if let analysis, abs(s.dehaze) > 0.001 {
            light = dehaze(light, amount: s.dehaze, analysis: analysis)
        }
        let localTone = abs(s.highlights) > 0.001 || abs(s.shadows) > 0.001
        var guide = light.applyingFilter("CILinearToSRGBToneCurve")
        if keepGuide || s.needsMasks || (localTone && analysis != nil) { guide = guide.insertingIntermediate() }

        let standard = StockLibrary.standard
        guard let stock = s.stock.flatMap(StockLibrary.stock) ?? standard else {
            assertionFailure("No Standard stock: the bundled stocks didn't load")
            return (light, guide)
        }
        let middleGrey = stock.header.input.middleGrey
        if localTone {
            light = FilmLight.shadowsHighlights(light, settings: s, middleGrey: middleGrey,
                                                base: analysis.map { upsample($0.base, guide: guide) }, analysis: analysis)
        }
        let layers = masks.flatMap { s.usesMasks ? MaskLayers(masks: $0, guide: guide) : nil }
        if let layers, let masks {
            let tone = s.masksInUse.filter { $0.hasTone && s[$0].usesTone }
            light = maskAdjust(light, layers: layers, settings: s, regions: tone) { image, region, a in
                FilmLight.regionTone(image, exposure: a.exposure, contrast: a.contrast,
                                     pivot: filmMidtone(masks.tones(region), settings: s))
            }
        }
        var picture = stock.render(light, amount: s.stockAmount, standard: standard,
                                   exposure: s.baseExposure + s.exposure, contrast: s.contrast)
        picture = FilmLight.levels(picture, whites: s.whites, blacks: s.blacks)
        // A custom stock: Standard, then the imported table (made for a finished Rec.709/sRGB
        // picture) faded in by Intensity, its shoulder meeting white at Standard's brightest.
        var monochrome = false
        if case .imported = s.look, let table = s.look?.table {
            picture = table.apply(to: picture, amount: s.lookAmount, white: StockLibrary.standardWhite)
            monochrome = table.isMonochrome
        }
        if let layers {
            let colour = s.masksInUse.filter { $0.hasColour && s[$0].usesColour }
            picture = maskAdjust(picture, layers: layers, settings: s, regions: colour) { image, _, a in
                Self.colour(image, warmth: a.warmth, saturation: a.saturation, hue: a.hue)
            }
        }
        if let faces = masks?.faces, s.usesFaces {
            picture = faceEnhance(picture, guide: guide, skin: s.faceSkin, eyes: s.faceEyes, mouth: s.faceMouth, faces: faces)
        }
        return (colourAndEffects(picture, settings: s, monochrome: monochrome), guide)
    }

    /// A mask region's mid-tone (`RegionTones`, measured on Apple's render at the base exposure)
    /// as linear light in a film edit's decode: Standard's curve undone on the grey axis, then
    /// the edit's Exposure.
    static func filmMidtone(_ tones: RegionTones, settings s: EditSettings) -> Double {
        let target = Float(tones.midtone)
        var linear = SRGB.decode(tones.midtone) / 2
        if let standard = StockLibrary.standard {
            // Bisection in stops: Standard's grey axis rises monotonically.
            var lo = -12.0, hi = 6.0
            for _ in 0..<30 {
                let mid = (lo + hi) / 2
                let x = Float(0.18 * pow(2, mid))
                let v = standard.render(linear: SIMD3(repeating: x), exposure: s.baseExposure)
                if (v.x + v.y + v.z) / 3 < target { lo = mid } else { hi = mid }
            }
            linear = 0.18 * pow(2, (lo + hi) / 2)
        }
        return linear * pow(2, s.exposure)
    }

    /// Masks (tone only with `curve`) and Face Enhance: the classic path's.
    static func masksAndFaces(_ image: CIImage, guide: CIImage, settings s: EditSettings, curve: ToneCurve,
                              masks: EditMasks?) -> CIImage {
        var image = image
        if let masks, s.usesMasks {
            image = maskAdjust(image, layers: MaskLayers(masks: masks, guide: guide), settings: s, regions: s.masksInUse) { image, region, a in
                var adjusted = image
                if region.hasTone, a.usesTone {
                    adjusted = tone(adjusted, exposure: a.exposure, contrast: a.contrast,
                                    tones: masks.tones(region), settings: s, curve: curve)
                }
                if region.hasColour, a.usesColour {
                    adjusted = colour(adjusted, warmth: a.warmth, saturation: a.saturation, hue: a.hue)
                }
                return adjusted
            }
        }
        if let faces = masks?.faces, s.usesFaces {
            image = faceEnhance(image, guide: guide, skin: s.faceSkin, eyes: s.faceEyes, mouth: s.faceMouth, faces: faces)
        }
        return image
    }

    /// Vibrance, Saturation, halation, grain, straighten and crop, vignette: the end of both paths.
    static func colourAndEffects(_ image: CIImage, settings s: EditSettings, monochrome: Bool) -> CIImage {
        var image = image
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
            image = FilmGrain.apply(to: image, amount: s.grain, size: s.grainSize, monochrome: monochrome)
        }
        // After the crop, so the corners are the picture's corners.
        return FilmOptics.vignette(geometry(image, settings: s), amount: s.vignette)
    }

    /// A small grey map from the analysis, upsampled to `guide`'s size following its edges.
    static func upsample(_ map: CIImage, guide: CIImage, spatialSigma: Double = 3, lumaSigma: Double = 0.12) -> CIImage {
        guide.applyingFilter("CIEdgePreserveUpsampleFilter", parameters: [
            "inputSmallImage": map,
            "inputSpatialSigma": spatialSigma,
            "inputLumaSigma": lumaSigma,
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

    /// Each of `regions` (in `MaskRegion` order: scene regions, then people on top) adjusted by
    /// `adjust` inside its mask.
    static func maskAdjust(_ image: CIImage, layers: MaskLayers, settings s: EditSettings, regions: [MaskRegion],
                           adjust: (CIImage, MaskRegion, EditSettings.MaskAdjustments) -> CIImage) -> CIImage {
        var out = image
        for region in regions {
            guard let mask = layers.mask(region) else { continue }
            out = blend(adjust(out, region, s[region]), over: out, mask: mask)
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

    /// The classic path's mask tone: exposure, then contrast from the region's own tones (`tones`, from the fixed decode),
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

    /// Face Enhance, three amounts 0…1, each part in its own mask (laid over the picture along its
    /// edges, like the other masks). `skin`: evened out where blotches and red patches stand out,
    /// keeping pores, relief and the face's shape (`smoothSkin`), in the faces' skin (heads and
    /// necks, `FaceParts.with(skin:)`). `eyes`: whites lose colour (red) and brighten; irises gain
    /// colour and fine contrast. `mouth`: teeth lose colour (yellow) and brighten; lips gain
    /// colour. Sizes follow the faces' median width at this rendering's scale; only the faces'
    /// surroundings are worked on.
    static func faceEnhance(_ image: CIImage, guide: CIImage, skin: Double, eyes: Double, mouth: Double,
                            faces: FaceParts) -> CIImage {
        let skin = min(max(skin, 0), 1), eyes = min(max(eyes, 0), 1), mouth = min(max(mouth, 0), 1)
        guard skin + eyes + mouth > 0.001, let anyMask = faces.masks.values.first, !faces.faces.isEmpty else { return image }
        let e = image.extent
        let scale = guide.extent.width / anyMask.extent.width
        let pictureFaceWidth = Double(percentile(faces.faces.map { Float($0.width) }, 0.5))
        let faceWidth = pictureFaceWidth * scale
        // Where any of it can act: each face with room for hair, neck and the blurs' reach
        // (picture pixels, top-left origin → this rendering's coordinates).
        let region = faces.faces.reduce(CGRect.null) { area, f in
            let b = f.bounds, w = f.width
            let r = CGRect(x: b.minX - w, y: b.minY - w, width: b.width + 2 * w, height: b.height + 3 * w)
            return area.union(CGRect(x: r.minX * scale, y: (anyMask.extent.height - r.maxY) * scale,
                                     width: r.width * scale, height: r.height * scale))
        }.intersection(e)
        guard !region.isEmpty else { return image }
        func mask(_ part: FaceParts.Part) -> CIImage? { faces.mask(part).map { upsample($0, guide: guide) } }
        func saturated(_ img: CIImage, _ amount: Double) -> CIImage {
            img.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + amount])
        }
        func whitened(_ img: CIImage, saturation: Double, ev: Double) -> CIImage {
            saturated(img, -saturation).applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev])
        }
        var out = image

        let fine = faceWidth * 0.008, coarse = faceWidth * 0.035, wide = faceWidth * 0.12
        // Faces too small to smooth are judged in the picture (the fixed decode), not this
        // rendering, so the preview and the full-size save agree.
        if skin > 0.001, pictureFaceWidth * 0.035 >= 1.5, let small = faces.mask(.skin) {
            let m = upsample(small, guide: guide)
            out = blend(smoothSkin(out, fine: fine, coarse: coarse, wide: wide, amount: skin, skin: m), over: out,
                        mask: upsample(skinCore(small, reach: coarse / scale), guide: guide))
        }
        if mouth > 0.001, let lips = mask(.lips) {
            out = blend(saturated(out, 0.35 * mouth), over: out, mask: lips)
        }
        if eyes > 0.001, let iris = mask(.iris) {
            let lively = saturated(out, 0.6 * eyes).applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: max(faceWidth * 0.01, 0.8), kCIInputIntensityKey: eyes,
            ]).cropped(to: e)
            out = blend(lively, over: out, mask: iris)
        }
        if eyes > 0.001, let whites = mask(.eyeWhites) {
            out = blend(whitened(out, saturation: 0.8 * eyes, ev: 0.4 * eyes), over: out, mask: whites)
        }
        if mouth > 0.001, let teeth = mask(.teeth) {
            out = blend(whitened(out, saturation: 0.85 * mouth, ev: 0.5 * mouth), over: out, mask: teeth)
        }
        return out.cropped(to: region).composited(over: image)
    }

    /// Encoded log: (log2(v + toe) + 14) / 16, so the working range sits in 0…1 for the curves;
    /// and back. The toe (2⁻⁸, ~5 % grey) keeps the curve from going steep near black, where the
    /// sampled curves' interpolation would darken deep shadows on the way through (blotches
    /// there count a little less as stops).
    private static let logToe = pow(2.0, -8.0)
    private static let toLog = curveSamples(count: 8192, domain: ToneCurve.maxValue) { v in (log2(max(v, 0) + logToe) + 14) / 16 }
    private static let fromLog = curveSamples(count: 4096, domain: 1.2) { v in max(pow(2, v * 16 - 14) - logToe, 0) }

    /// How much of a band (encoded stops, offset 0.5) to take away, at full amount: none under
    /// `from` stops, all of it beyond `to`. Scaled by the amount afterwards (it's linear in it).
    private static func cut(from: Double, to: Double) -> [Float] {
        curveSamples(count: 2048, domain: 1) { v in
            let d = v - 0.5
            return d * ramp(abs(d) * 16, from, to)
        }
    }
    /// Colour departures are small (a red patch is a few hundredths of a stop off): from 0.005
    /// stops, all of it by 0.04. Light and dark: from 0.05 stops, all by 0.2 (75 % at most).
    private static let colourCut = cut(from: 0.005, to: 0.04)
    private static let lightCut = cut(from: 0.05, to: 0.2)

    /// Skin smoothing as a retoucher's frequency separation, done automatically:
    ///
    /// - Work in stops (log2), so how much a blotch stands out means the same in shadow and light.
    /// - Split three ways: fine detail (pores, below `fine`) is kept; the face's shape and light
    ///   (an edge-aware low layer: a joint bilateral blur, shrinking the picture and enlarging it
    ///   back along its own edges, so it stops at a nostril, a smile line or the jaw) are kept; the
    ///   band between is what's worked on. Its light and dark (the mean of the channels' stops) up
    ///   to `coarse`, beyond which is relief and shape; its colour (each channel's departure from
    ///   that mean, no light in it) up to `wide` (red patches span a tenth of a face or more, and
    ///   colour doesn't carry shape), against the average of the skin alone (`skin` mask), so a
    ///   jacket or the background never pulls it.
    /// - Reduce only what stands out: each part of the band by how far it departs from the skin
    ///   round it. Under a threshold (normal texture, fine lines) it's left alone; beyond, it's
    ///   reduced more and more (`colourCut`, `lightCut`).
    static func smoothSkin(_ image: CIImage, fine: Double, coarse: Double, wide: Double, amount a: Double,
                           skin: CIImage) -> CIImage {
        let e = image.extent
        let log = applyCurve(toLog, to: image, domain: ToneCurve.maxValue, colorSpace: linearSRGB)
        let clamped = log.clampedToExtent()
        let detail = fine >= 0.5 ? clamped.applyingGaussianBlur(sigma: fine) : clamped
        /// a − b + bias, alpha reset.
        func difference(_ a: CIImage, _ b: CIImage, bias: Double = 0) -> CIImage {
            channelMatrix(a, scale: SIMD3(repeating: 1), bias: SIMD3(repeating: bias))
                .applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: channelMatrix(b, scale: SIMD3(repeating: -1))])
                .cropped(to: e).settingAlphaOne(in: e)
        }
        // Light: the edge-aware low layer at `coarse` (shrunk, blurred first so it doesn't alias,
        // then enlarged along the picture's edges), the band's mean over the channels.
        let origin = CGAffineTransform(translationX: -e.minX, y: -e.minY)
        let small = clamped.applyingGaussianBlur(sigma: coarse * 0.5).cropped(to: e).transformed(by: origin)
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 1 / max(coarse, 1), kCIInputAspectRatioKey: 1])
        let low = upsample(small, guide: image.transformed(by: origin), spatialSigma: 2, lumaSigma: 0.06)
            .transformed(by: origin.inverted())
        let lightBand = grey(difference(detail, low, bias: 0.5), weights: SIMD3(repeating: 1 / 3.0))
        // Colour: against the skin's own average at `wide`, blur(log · skin) / blur(skin). Core
        // Image's divide clips at 1, so the quotient (encoded stops, 0…~1) is taken at 0.9 and
        // scaled back. The band minus its own mean over the channels (I − J/3), offset 0.5.
        let m = skin.clampedToExtent()
        let num = channelMatrix(clamped.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: m]),
                                scale: SIMD3(repeating: 0.9)).applyingGaussianBlur(sigma: wide)
        let den = channelMatrix(m.applyingGaussianBlur(sigma: wide), scale: SIMD3(repeating: 1), bias: SIMD3(repeating: 0.001))
        let average = channelMatrix(den.applyingFilter("CIDivideBlendMode", parameters: [kCIInputBackgroundImageKey: num]),
                                    scale: SIMD3(repeating: 1 / 0.9))
        let colourBand = difference(detail, average).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 2 / 3.0, y: -1 / 3.0, z: -1 / 3.0, w: 0),
            "inputGVector": CIVector(x: -1 / 3.0, y: 2 / 3.0, z: -1 / 3.0, w: 0),
            "inputBVector": CIVector(x: -1 / 3.0, y: -1 / 3.0, z: 2 / 3.0, w: 0),
            "inputBiasVector": CIVector(x: 0.5, y: 0.5, z: 0.5, w: 0),
        ])
        let cut = channelMatrix(applyCurve(colourCut, to: colourBand, domain: 1, colorSpace: linearSRGB), scale: SIMD3(repeating: a))
            .applyingFilter("CIAdditionCompositing", parameters: [
                kCIInputBackgroundImageKey: channelMatrix(applyCurve(lightCut, to: lightBand, domain: 1, colorSpace: linearSRGB),
                                                          scale: SIMD3(repeating: 0.75 * a)),
            ])
        return applyCurve(fromLog, to: difference(log, cut), domain: 1.2, colorSpace: linearSRGB)
    }

    /// Where skin smoothing may act: the skin mask (any resolution; `reach` in its pixels) shrunk
    /// by the blurs' reach (near hair, eyes or background they'd mix those in, a halo), then
    /// softened.
    static func skinCore(_ skin: CIImage, reach: Double) -> CIImage {
        skin.clampedToExtent()
            .applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: reach * 1.5])
            .applyingGaussianBlur(sigma: reach).cropped(to: skin.extent)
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
        if masks == nil, settings.needsMasks {
            masks = try EditMasks.measure(source, baseExposure: settings.baseExposure, scene: settings.usesScene,
                                          faces: settings.needsFaceParts)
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
