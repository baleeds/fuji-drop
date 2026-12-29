import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers

/// Renders an `EditSettings` from a RAW file (RAF, or one of our DNGs) through its film stock
/// (`docs/FILM-PLAN.md`), the same way for the live preview and the saved photo:
///
/// 1. RAW decode (`CIRAWFilter`), scene-linear (`decode`): exposure, white balance and (RAFs)
///    noise reduction and sharpening, Apple's tone steps off, highlight headroom kept.
/// 2. `finish`: dehaze, Highlights/Shadows and the masks' tone on the light, the stock,
///    Whites/Blacks, the masks' colour, Face Enhance, colour (Vibrance, Saturation, the colour
///    editor and wheels), halation, grain, straighten, crop, vignette. Global, or driven by maps measured at a fixed size (`EditAnalysis`,
///    `EditMasks`), so the 1500 px preview and the 16 MP output match.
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
    ///
    /// Nothing is cached across renders, here or with `insertingIntermediate` (always
    /// `cache: false`): on the iPhone, cached intermediates came back as the wrong picture,
    /// black or another map (the editor's black frames, Dec 2026; docs/render-spike.md).
    nonisolated(unsafe) public static let context = CIContext(options: [
        .cacheIntermediates: false,
        .workingFormat: CIFormat.RGBAh,
    ])
    /// A slider's interactive frames (`Quality.interactive`), drawn on their own context (its own
    /// GPU command queue) so they don't wait behind a big render on `context` (the release's
    /// exact picture, the sharp zoomed area): on a Mac, frames during a full-size render took
    /// 42 ms here against 123 on the shared one (14 with nothing else running).
    nonisolated(unsafe) public static let interactiveContext = CIContext(options: [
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
        /// A linear DNG we wrote (a merge or a single save; `DNGWriter.isOurs`). Core Image
        /// neither denoises nor sharpens it, so ours does (`developsDetail`).
        public let isOurDNG: Bool
        /// Our noise reduction and RAW Sharpening (`LibRawBacking.detail`) develop this file's
        /// decode: a RAF on LibRaw, or one of our DNGs. Asked each time: a RAF's backing can fail
        /// mid-run and fall back to Core Image's own.
        public var developsDetail: Bool { isOurDNG || LibRawBacking.uses(url) }
        /// From EXIF, for the starting noise reduction (`NoiseTuning`).
        public let iso: Double?
        /// A merged DNG's light in frames (`DNGWriter.mergedLight`; 1 for a single frame).
        public let mergedLight: Double
        /// The ISO a single frame with this one's noise would have: a merge of N frames of light
        /// is about N times cleaner (its noise ÷ √N). For holding detail back (`DetailTuning`).
        public var noiseISO: Double? { iso.map { $0 / mergedLight } }
        /// A merge of frames (more than one frame of light), not a single frame.
        public var isMerge: Bool { mergedLight > 1.05 }
        /// The frame's noise for holding detail back: `noiseISO` and its camera's points.
        public var frameNoise: FrameNoise? { noiseISO.map { FrameNoise(iso: $0, points: camera.detailNoise) } }
        /// The exposure compensation the photographer dialled in (EXIF), stops; 0 if unknown.
        public let exposureCompensation: Double
        /// The lens's 35 mm-equivalent focal length (EXIF), for Vertical and Horizontal
        /// (`EditSettings.focal35`); 0 if the file doesn't say.
        public let focal35: Double
        /// The lens's shading correction (`LensShading`, the Detail tool's Vignetting), from its
        /// EXIF lens, focal length and aperture; nil for a lens without a profile, and for a DNG
        /// we didn't write (`LensShading.corrects`). Kept with an edit (`EditSettings.shadingProfile`).
        public let shadingProfile: LensShading.Correction?
        /// The lens's distortion (`LensDistortion`, the Detail tool's Distortion) at its focal
        /// length; nil as `lensShading`. Kept with an edit (`EditSettings.distortionProfile`).
        public let distortionProfile: LensDistortion.Profile?
        /// The camera that made it (`Cameras`): its starting exposure and noise tuning.
        public let camera: CameraProfile
        /// Core Image's own noise reduction and sharpening for this file, for a camera with no
        /// table of its own (`tunedNoise`).
        public let appleNoise: EditSettings.Noise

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
            let properties = ImageLoading.properties(at: url)
            let exif = Exposure(properties: properties)
            iso = exif?.iso
            let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
            let software = tiff?[kCGImagePropertyTIFFSoftware as String] as? String
            mergedLight = DNGWriter.mergedLight(software: software)
            isOurDNG = url.pathExtension.lowercased() == "dng" && DNGWriter.isOurs(software: software)
            exposureCompensation = exif?.bias ?? 0
            let exifDictionary = properties[kCGImagePropertyExifDictionary as String] as? [String: Any]
            focal35 = Exposure.number(exifDictionary?[kCGImagePropertyExifFocalLenIn35mmFilm as String]).map { max($0, 0) } ?? 0
            // The lens corrections, by the lens's Lensfun profiles (0 focal35: unknown).
            if LensShading.corrects(url, software: software) {
                let lens = CameraInfo.lens(in: properties), make = tiff?[kCGImagePropertyTIFFMake as String] as? String
                let focal = Exposure.number(exifDictionary?[kCGImagePropertyExifFocalLength as String])
                distortionProfile = LensDistortion.profile(lens: lens, maker: make, focal: focal, focal35: focal35)
                shadingProfile = LensShading.correction(lens: lens, maker: make, focal: focal, focal35: focal35,
                                                     aperture: Exposure.number(exifDictionary?[kCGImagePropertyExifFNumber as String]))
            } else {
                (distortionProfile, shadingProfile) = (nil, nil)
            }
            camera = Cameras.profile(of: url, properties: properties)
            exposurePushStops = camera.makerNotes(of: url)?.exposurePushStops ?? 0
            appleNoise = EditSettings.Noise(luminance: Double(f.luminanceNoiseReductionAmount),
                                            color: Double(f.colorNoiseReductionAmount), sharpness: Double(f.sharpnessAmount))
        }

        /// Stops the camera held the RAW down, from its maker note (`MakerNotes`: a Fujifilm
        /// RAF's DR100/200/400 is 0/1/2); 0 for our DNGs (merges normalise brightness), other
        /// makes and unknown files.
        public let exposurePushStops: Double

        /// A new film edit's base exposure (`docs/FILM-PLAN.md` M3): its camera's starting
        /// exposure (`CameraProfile.startExposure`: Standard's constant for a Fujifilm) plus the
        /// frame's DR stops, whatever the stock (each stock's header makes it as bright as
        /// Standard at the same exposure). Deterministic: no image matching.
        public var filmBaseExposure: Double { camera.startExposure + exposurePushStops }
    }

}

extension EditRenderer.Source {
    /// White balance as a mired offset from this file's as-shot (positive: warmer), so it
    /// carries over between files that read as-shot differently. Kept within 2000–50000 K.
    public func kelvin(miredOffset: Double) -> Double { Self.kelvin(asShotTemperature, miredOffset: miredOffset) }

    /// `base` Kelvin moved `miredOffset` mireds (positive: bluer light, so a warmer picture),
    /// kept within 2000–50000 K.
    static func kelvin(_ base: Double, miredOffset: Double) -> Double {
        min(max(1e6 / max(1e6 / base - miredOffset, 20), 2000), 50000)
    }

    public func miredOffset(of kelvin: Double) -> Double {
        1e6 / asShotTemperature - 1e6 / kelvin
    }

    // The editors' white-balance sliders (−1…1, 0 at as shot), the same on every device, and a
    // mask's (`MaskAdjustments.temperature`, `tint`, 0 at the edit's own).

    /// Temperature slider: ±150 mired (warmer to the right), so equal steps look like equal
    /// colour steps. Tint slider: ±100.
    public static let temperatureSliderMireds = 150.0
    public static let tintSliderUnits = 100.0

    public func temperature(atSlider position: Double) -> Double { kelvin(miredOffset: position * Self.temperatureSliderMireds) }

    public func temperatureSlider(_ kelvin: Double) -> Double {
        min(max(miredOffset(of: kelvin) / Self.temperatureSliderMireds, -1), 1)
    }

    public func tint(atSlider position: Double) -> Double { asShotTint + position * Self.tintSliderUnits }

    public func tintSlider(_ tint: Double) -> Double { (tint - asShotTint) / Self.tintSliderUnits }

    /// `settings`' white balance: as shot where it isn't set.
    public func temperature(of settings: EditSettings) -> Double { settings.temperature ?? asShotTemperature }
    public func tint(of settings: EditSettings) -> Double { settings.tint ?? asShotTint }

    /// What an edit stores for a white balance set by a slider or by Claude: nil (as shot) within
    /// `asShotZone` of the slider's middle, where both sliders snap back to it.
    public func storedTemperature(_ kelvin: Double) -> Double? { abs(temperatureSlider(kelvin)) < Self.asShotZone ? nil : kelvin }
    public func storedTint(_ tint: Double) -> Double? { abs(tintSlider(tint)) < Self.asShotZone ? nil : tint }
    static let asShotZone = 0.005

    /// A mask's Temperature slider as the Kelvin its region is balanced for, the edit's own
    /// being `edit` (nil: as shot).
    public func regionTemperature(slider v: Double, edit: Double?) -> Double {
        Self.kelvin(edit ?? asShotTemperature, miredOffset: v * Self.temperatureSliderMireds)
    }

    /// "5550 K": kelvin to the nearest 50, as the Temperature slider shows it.
    public static func kelvinLabel(_ k: Double) -> String { "\(Int((k / 50).rounded()) * 50) K" }

    /// "+12": a Tint slider's position as it shows it.
    public static func tintLabel(_ position: Double) -> String { String(format: "%+.0f", position * 100) }

    /// A mask's Temperature slider as its region's Kelvin, the edit's own being `edit`.
    public func regionTemperatureLabel(slider v: Double, edit: Double?) -> String {
        Self.kelvinLabel(regionTemperature(slider: v, edit: edit))
    }
}

extension EditRenderer {
    // MARK: Pipeline

    /// Step 1: the RAW decode at `scale` (1 = full resolution), linear (`decodeLinear`), with the
    /// edit's removals put in (`RemovalPatches.apply`). Everything that measures a decode (the
    /// editor's preview, `EditAnalysis`) goes through here, so it measures what the render uses.
    public static func decode(_ source: Source, settings: EditSettings, scale: Double = 1) throws -> CIImage {
        withRemovals(try decodeLinear(source, settings: settings, scale: scale), source: source, settings: settings)
    }

    /// `decoded` (`decodeLinear`'s) with the edit's removals put in.
    static func withRemovals(_ decoded: CIImage, source: Source, settings: EditSettings) -> CIImage {
        settings.renderedPatches.isEmpty ? decoded : RemovalPatches.apply(decoded, source: source, settings: settings)
    }

    /// `CIRAWFilter` for `source` with the edit's exposure, white balance and noise reduction,
    /// highlight headroom kept, at `scale`.
    static func rawFilter(_ source: Source, settings: EditSettings, scale: Double) throws -> CIRAWFilter {
        let backing = LibRawBacking.backing(for: source.url)
        guard let f = CIRAWFilter(imageURL: backing ?? source.url) else { throw RenderError.cannotDecode(source.url.lastPathComponent) }
        f.scaleFactor = Float(min(1, max(scale, 0.01)))
        f.extendedDynamicRangeAmount = 1
        f.exposure = Float(settings.baseExposure + settings.exposure)
        let kelvin = source.temperature(of: settings), tint = source.tint(of: settings)
        if backing != nil {
            // The same light reads as another Kelvin and tint through the backing's colour
            // matrix (LibRaw's) than through Core Image's profile for the RAF (an X-T4 frame: 5051 K
            // tint 2.3 against 5070 K tint 19.7), so the edit's white balance is carried over as its
            // change from as shot (mireds, tint units), from the backing's own as-shot.
            f.neutralTemperature = Float(Source.kelvin(Double(f.neutralTemperature), miredOffset: source.miredOffset(of: kelvin)))
            f.neutralTint = Float(Double(f.neutralTint) + tint - source.asShotTint)
        } else {
            f.neutralTemperature = Float(kelvin)
            f.neutralTint = Float(tint)
        }
        if let n = settings.noise { f.apply(n) }
        // Ours in place of Core Image's own (a DNG's opcodes, a camera's maker data): never both.
        if settings.usesLensProfiles, f.isLensCorrectionSupported { f.isLensCorrectionEnabled = false }
        if backing == nil, LibRawBacking.uses(source.url) {
            // Our noise reduction and sharpening stand in for Core Image's (`decodeLinear`): its
            // own are off on the RAF's decode before the backing is made, so the controls mean
            // the same as on the backing.
            f.apply(EditSettings.Noise(luminance: 0, color: 0, sharpness: 0))
            if f.isMoireReductionSupported { f.moireReductionAmount = 0 }
        }
        return f
    }

    /// The film engine's RAW decode (`docs/FILM-PLAN.md`): scene-linear light (white balance,
    /// noise reduction, exposure, headroom) with every Apple tone step off, so the film stock
    /// does all the tone mapping:
    /// - `boostAmount 0`: no global tone curve;
    /// - `localToneMapAmount 0`: no local tone mapping;
    /// - `shadowBias 0`: no extra black subtracted. Core Image's default (3 on X-T1 RAFs)
    ///   removes about 20/48/25 raw levels (R/G/B) beyond the RAF's black level, which darkens
    ///   the deepest shadows by up to several stops; at 0 the decode matches the raw values
    ///   (black level subtracted) to within ~0.05 stop down to 8 levels of 16383.
    /// Values below zero (sensor noise around black) are kept.
    ///
    /// Exposure over `maxDecoderExposure` is a gain on the decoded light instead: asked for more,
    /// Core Image caps the light near 3 (linear), so a view through a window or a bright sky lost
    /// most of a brightened photo's lift and came out flat once its mask pulled it back down
    /// (DSCF3806 at Auto's +1.99: the window's light at 1–2 rose 1.2 stops, at 2+ 0.45).
    public static func decodeLinear(_ source: Source, settings: EditSettings, scale: Double = 1) throws -> CIImage {
        developed(try decodeLight(source, settings: settings, scale: scale), source: source, settings: settings)
    }

    /// `decodeLinear` in two parts. This one reads the file: the light the decoder gives for the
    /// edit's white balance and exposure (up to `maxDecoderExposure`), and, on a RAW Core Image
    /// develops (not a RAF on LibRaw), its noise reduction. `developed` does the rest in memory,
    /// so a decode held from here (`sameLight`) serves every edit that differs from it only in
    /// what `developed` does: our noise reduction and sharpening, and Exposure above the
    /// decoder's.
    static func decodeLight(_ source: Source, settings: EditSettings, scale: Double) throws -> DecodedLight {
        var decoderSettings = settings
        if decoderGain(settings) > 0 { (decoderSettings.baseExposure, decoderSettings.exposure) = (maxDecoderExposure, 0) }
        let f = try rawFilter(source, settings: decoderSettings, scale: scale)
        f.boostAmount = 0
        f.localToneMapAmount = 0
        f.shadowBias = 0
        guard let image = f.outputImage else { throw RenderError.cannotDecode(source.url.lastPathComponent) }
        return DecodedLight(image: image, scale: Double(f.scaleFactor))
    }

    /// `decodeLight`'s light, and the scale (of full size) the decoder made it at.
    struct DecodedLight {
        var image: CIImage
        var scale: Double
    }

    /// The rest of `decodeLinear` on `light` (`decodeLight`'s): where `Source.developsDetail`,
    /// our noise reduction and sharpening (`LibRawBacking.detail`); then Exposure above the
    /// decoder's.
    static func developed(_ light: DecodedLight, source: Source, settings: EditSettings) -> CIImage {
        let gain = decoderGain(settings)
        var image = light.image
        if settings.usesLensShading, let shading = settings.shadingProfile { image = shading.apply(image, amount: settings.lensShading) }
        if source.developsDetail {
            image = LibRawBacking.detail(image, noise: settings.noise ?? source.tunedNoise, scale: light.scale, gain: gain)
        }
        guard gain > 0 else { return image }
        return image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: gain])
    }

    /// Whether `decodeLight` gives the same light for `a` as for `b`.
    static func sameLight(_ a: EditSettings, _ b: EditSettings, source: Source) -> Bool {
        min(a.baseExposure + a.exposure, maxDecoderExposure) == min(b.baseExposure + b.exposure, maxDecoderExposure)
            && a.temperature == b.temperature && a.tint == b.tint
            && (source.developsDetail || a.noise == b.noise) && a.usesLensProfiles == b.usesLensProfiles
    }

    /// Exposure (stops) applied to the decoded light rather than asked of the decoder.
    static func decoderGain(_ s: EditSettings) -> Double { max(s.baseExposure + s.exposure - maxDecoderExposure, 0) }

    /// The most exposure (stops) `decodeLinear` asks Core Image for. At 0 the decode's light
    /// keeps its full range (to the sensor's clip); from about +1 it starts to cap.
    static let maxDecoderExposure = 0.0

    /// Stands in for re-decoding while exposure or white balance are being dragged: `decoded`
    /// was made with `old`; returns roughly what decoding with `new` would give.
    public static func approximate(_ decoded: CIImage, decodedWith old: EditSettings, as new: EditSettings,
                                   source: Source) -> CIImage {
        var image = decoded
        let stops = (new.baseExposure + new.exposure) - (old.baseExposure + old.exposure)
        if abs(stops) > 0.001 {
            image = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: stops])
        }
        let oldT = source.temperature(of: old), oldTint = source.tint(of: old)
        let newT = source.temperature(of: new), newTint = source.tint(of: new)
        if abs(oldT - newT) > 1 || abs(oldTint - newTint) > 0.1 {
            image = whiteBalance(image, from: (oldT, oldTint), to: (newT, newTint))
        }
        // Vignetting moved (or put in or taken out): the gain to the new amount from the old.
        let shading = (old: old.usesLensShading ? old.lensShading : 0, new: new.usesLensShading ? new.lensShading : 0)
        if abs(shading.new - shading.old) > 0.001, let profile = new.shadingProfile ?? old.shadingProfile {
            image = profile.apply(image, amount: shading.new - shading.old)
        }
        return image
    }

    /// `light` decoded at white balance `from` (Kelvin, tint) as if decoded at `to`.
    static func whiteBalance(_ light: CIImage, from: (kelvin: Double, tint: Double), to: (kelvin: Double, tint: Double)) -> CIImage {
        let wb = CIFilter.temperatureAndTint()
        wb.inputImage = light
        wb.neutral = CIVector(x: CGFloat(to.kelvin), y: CGFloat(to.tint))
        wb.targetNeutral = CIVector(x: CGFloat(from.kelvin), y: CGFloat(from.tint))
        return wb.outputImage ?? light
    }

    /// Step 2 (`filmFinish`): `analysis` (from `EditAnalysis.analyze`) is needed for dehaze and
    /// the local part of Highlights and Shadows, `masks` for the Masks tool and Face Enhance;
    /// without them those are skipped. `noise` (`Source.frameNoise`) holds positive Texture and
    /// Sharpening back on noisy frames (nil: not at all).
    public static func finish(_ decoded: CIImage, settings s: EditSettings, analysis: EditAnalysis? = nil,
                              masks: EditMasks? = nil, noise: FrameNoise? = nil) -> CIImage {
        finishWithGuide(decoded, settings: s, analysis: analysis, masks: masks, noise: noise).picture
    }

    /// `finish`, and what the masks were laid over (Show Mask lays its tint over the same, so it
    /// lines up with what the masks change): the light sRGB-encoded (kept as an intermediate
    /// when `keepGuide`).
    public static func finishWithGuide(_ decoded: CIImage, settings s: EditSettings, analysis: EditAnalysis? = nil,
                                       masks: EditMasks? = nil, noise: FrameNoise? = nil,
                                       keepGuide: Bool = false) -> (picture: CIImage, guide: CIImage) {
        filmFinish(decoded, settings: s, analysis: analysis, masks: masks, noise: noise, keepGuide: keepGuide)
    }

    /// The film engine's step 2 (`docs/FILM-PLAN.md`): `decoded` is scene-linear light with the
    /// exposure in it (`decodeLinear`). On the light: dehaze, Highlights and Shadows, the masks'
    /// exposure and contrast (`FilmLight`), so they move light along the stock's curve. Then the
    /// stock with Contrast, mixed with Standard by Intensity; Whites and Blacks as paper levels;
    /// an imported table for a custom stock (`StockChoice.custom`); the Detail tool's Texture,
    /// Clarity and Sharpening, then the masks' detail and colour and Face Enhance on the picture;
    /// colour, effects and geometry.
    ///
    /// The maps (local tone, masks, faces) are laid over the light sRGB-encoded, the guide:
    /// display-like contrast, as `upsample`'s edge test expects (linear light has almost none in
    /// the shadows, so maps would bleed across dark edges). It's the decode at the base exposure,
    /// before Exposure and Dehaze: the edge tests (`upsample`'s luma sigma, `GuidedMask.eps`) are
    /// absolute contrasts, so a guide that followed those sliders would move the masks' edges as
    /// they're dragged. Kept as an intermediate when used.
    /// How `filmFinish` calls `s`'s stock, for Smart Contrast to judge depth through
    /// (`AreaTone.Picture`); `stock` and `refined` as it found them.
    static func areaPicture(_ s: EditSettings, stock: FilmStock, refined: StockVersion?) -> AreaTone.Picture {
        AreaTone.Picture(stock: stock, standard: StockLibrary.standard, amount: (refined?.baseAmount ?? 1) * s.stockAmount,
                         exposure: s.baseExposure + s.exposure, contrast: s.contrast,
                         tone: (refined?.film ?? FilmTone()).faded(s.stockAmount))
    }

    /// `areaPicture` for `s`'s own stock; nil without the bundled stocks.
    static func areaPicture(_ s: EditSettings) -> AreaTone.Picture? {
        let refined = refinedStock(s)
        guard let stock = refined?.baseStock ?? StockLibrary.stock(s.stock) ?? StockLibrary.standard else { return nil }
        return areaPicture(s, stock: stock, refined: refined)
    }

    /// Shadows and Highlights as `filmFinish` makes them: their regional share on the frame's
    /// areas (new edits, `areaTone`: the area grid, `AreaTone`), then the tone curve with the rest.
    /// `area` and `curve`: which of the two (Show Tone Map's parts). `resolver`: the photo's masks,
    /// for the Subject and people deepening holds back on.
    static func shadowsHighlights(_ light: CIImage, settings s: EditSettings, analysis: EditAnalysis?, base: CIImage?,
                                  stock: FilmStock, refined: StockVersion?, area: Bool = true, curve: Bool = true,
                                  resolver: () -> MaskResolver) -> CIImage {
        var light = light
        let middleGrey = stock.header.input.middleGrey
        if area, s.usesAreaTone {
            let shift = analysis.map { (s.baseExposure + s.exposure) - ($0.decodedWith.baseExposure + $0.decodedWith.exposure) } ?? 0
            // The Subject and people: the larger of their masks, where deepening holds back.
            let held: CIImage?
            if s.shadows < -0.001 {
                let r = resolver()
                held = [r.mask(.subject), r.mask(.person)].compactMap { $0 }
                    .reduce(nil as CIImage?) { a, m in a.map { m.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: $0]) } ?? m }
            } else {
                held = nil
            }
            let black = min((analysis?.blackStops ?? FilmTuning.blackCap) + shift + log2(0.18 / middleGrey), FilmTuning.blackCap)
            light = AreaTone.apply(light, shadows: s.shadows * s.effectiveShadowsLocal, highlights: s.highlights * s.effectiveHighlightsLocal,
                                   picture: areaPicture(s, stock: stock, refined: refined), levels: analysis?.areaLevels,
                                   guide: base, shift: shift, hold: held, black: black)
        }
        if curve, abs(s.highlights) > 0.001 || abs(s.shadows) > 0.001 {
            light = FilmLight.shadowsHighlights(light, settings: s, middleGrey: middleGrey, base: base, analysis: analysis,
                                                neighbourhood: !s.areaTone)
        }
        return light
    }

    static func filmFinish(_ decoded: CIImage, settings s: EditSettings, analysis: EditAnalysis?,
                           masks: EditMasks?, noise: FrameNoise? = nil, keepGuide: Bool = false) -> (picture: CIImage, guide: CIImage) {
        var light = decoded
        let localTone = abs(s.highlights) > 0.001 || abs(s.shadows) > 0.001
        let fixed = abs(s.exposure) > 0.001
            ? decoded.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -s.exposure]) : decoded
        // Held maps (`HeldMaps`) follow this guide without being keyed on it: it changes only with
        // the decode, which they're kept with.
        var guide = maskGuide(fixed)
        if keepGuide || s.needsMasks || s.usesMasks || (localTone && analysis != nil) { guide = guide.insertingIntermediate(cache: false) }
        // Without the photo's masks (not needed, or not come yet), gradients still draw; masks
        // found in the photo are left out until they come.
        let masks = masks ?? .unmeasured
        let layers = s.usesMasks ? MaskResolver(masks: masks, guide: guide) : nil
        // People with Portrait values of their own (docs/PER-PERSON-PLAN.md): their passes apart.
        let people = layers == nil && !s.usesFaces ? nil : PortraitPasses(settings: s, masks: masks, guide: guide)
        /// The active layers whose adjustments `uses` for a pass reading `sliders`, with their masks.
        func passes(_ sliders: [MaskSlider], _ uses: (EditSettings.MaskAdjustments) -> Bool) -> [(mask: CIImage, layer: Mask)] {
            guard let layers else { return [] }
            if let people { return people.passes(s.activeLayers, resolver: layers, sliders: sliders, uses: uses) }
            return layers.passes(s.activeLayers.filter { uses($0.adjustments) })
        }
        // Lens Blur first of all: defocus is optical, so everything after sees the smoothed light
        // as any other (docs/BOKEH-PLAN.md). The masks and the guide stay the sharp decode's. It
        // needs the Subject (depth order) even with no masks.
        if s.usesLensBlur {
            light = LensBlur.apply(light, settings: s, layers: layers ?? MaskResolver(masks: masks, guide: guide),
                                   masks: masks, guide: guide)
        }
        if let analysis, abs(s.dehaze) > 0.001 {
            light = dehaze(light, amount: s.dehaze, analysis: analysis)
        }

        let standard = StockLibrary.standard
        // A refined stock renders its base stock at the base's own Intensity times the photo's,
        // so Intensity fades the whole look toward Standard; its colour settings come after
        // (`colourAndEffects`). Its version not here yet: Standard meanwhile.
        let refined = refinedStock(s)
        guard let stock = refined?.baseStock ?? StockLibrary.stock(s.stock) ?? standard else {
            assertionFailure("No Standard stock: the bundled stocks didn't load")
            return (light, guide)
        }
        let middleGrey = stock.header.input.middleGrey
        // The analysis' base layer laid over the picture, once: for Highlights and Shadows' local
        // part and the masks' Highlights.
        let needsBase = localTone || s.usesMaskBase
        let base = needsBase ? analysis.map { heldUpsample($0.base, guide: guide, precise: true) } : nil
        if localTone {
            light = shadowsHighlights(light, settings: s, analysis: analysis, base: base, stock: stock, refined: refined) {
                layers ?? MaskResolver(masks: masks, guide: guide)
            }
        }
        if let layers {
            // Each layer's own white balance, then its haze removed, then its tone.
            light = maskAdjust(light, passes: passes([.temperature, .tint], \.usesBalance)) { image, a in
                lightBalance(image, adjustments: a, settings: s, asShot: masks.asShot)
            }
            if let analysis {
                let hazy = s.activeLayers.filter(\.adjustments.usesDehaze)
                light = maskAdjust(light, layers: layers, of: hazy) { image, a in
                    dehaze(image, amount: a.dehaze, analysis: analysis)
                }
            }
            let tone = passes([.exposure, .contrast, .highlights, .shadows], \.usesTone)
            // Highlights measure each pixel's region from the base layer at this decode's light
            // (without an analysis, each pixel's own luminance).
            let shift = analysis.map { (s.baseExposure + s.exposure) - ($0.decodedWith.baseExposure + $0.decodedWith.exposure) } ?? 0
            // In render order (`layers`), so a layer sees the tone of those before it (the
            // skin's Highlights measure it after People's or the Subject's Exposure).
            for (mask, layer) in tone {
                let a = layer.adjustments, pivot = filmMidtone(masks.tones(layer), settings: s)
                if s.blendsInStops(layer) {
                    light = FilmLight.maskedTone(light, mask: mask, adjustments: a, region: layer.region, pivot: pivot,
                                                 base: a.readsBase ? base ?? grey(light) : nil, shift: shift,
                                                 stock: stock, exposure: s.baseExposure + s.exposure)
                } else {
                    light = blend(FilmLight.regionTone(light, exposure: a.exposure, contrast: a.contrast, pivot: pivot), over: light, mask: mask)
                }
            }
        }
        // Soften: the most saturated colours eased in, last before the stock reads the light.
        light = ColorSoften.apply(light, amount: s.soften)
        var picture = stock.render(light, amount: (refined?.baseAmount ?? 1) * s.stockAmount, standard: standard,
                                   exposure: s.baseExposure + s.exposure, contrast: s.contrast,
                                   tone: (refined?.film ?? FilmTone()).faded(s.stockAmount))
        picture = FilmLight.levels(picture, whites: s.whites, blacks: s.blacks)
        // A custom stock: Standard, then the imported table (made for a finished Rec.709/sRGB
        // picture) faded in by Intensity, its shoulder meeting white at Standard's brightest.
        var monochrome = false
        if let ref = s.look, let table = CustomLooks.shared.lut(ref.id)?.table {
            picture = table.apply(to: picture, amount: s.lookAmount, white: StockLibrary.standardWhite)
            monochrome = table.isMonochrome
        }
        // Detail: the Detail tool's on the whole frame, and in each mask that has its own, all
        // added at each pixel (a mask's sliders are offsets on the whole frame's, overlapping
        // masks add up) and applied once from the same picture: sky −0.05 under a whole-frame
        // +0.05 is exactly none, not a boost and then a cut.
        let noiseLimit = DetailTuning.noiseLimit(noise, exposure: s.exposure)
        let whole = s.detail
        // A mask's own detail; an edit from version 12 or earlier keeps its masks' Clarity as it
        // made it (below), the rest goes through the bands like any edit's.
        func own(_ layer: Mask) -> EditSettings.MaskAdjustments { s.bandDetail(layer.adjustments) }
        let detailed = layers == nil ? [] : s.activeLayers.filter { own($0).usesDetail }
        // The most and least any pixel can get, so the bands made cover every sum.
        func extreme(_ pick: (Double) -> Double) -> EditSettings.MaskAdjustments {
            detailed.map(own).reduce(whole) { sum, a in
                var sum = sum
                sum.detail = .init(clarity: sum.clarity + pick(a.clarity), texture: sum.texture + pick(a.texture),
                                   sharpening: sum.sharpening + pick(a.sharpening))
                return sum
            }
        }
        if whole.usesDetail || !detailed.isEmpty,
           let bands = DetailBands(picture, using: [whole, extreme { max($0, 0) }, extreme { min($0, 0) }]
                                       + detailed.map { own($0).addingDetail(whole) }, noiseLimit: noiseLimit) {
            var amounts = DetailAmounts(whole: whole)
            if let layers {
                // Skin is left to Face Enhance: a mask's detail stops at it (the subject's Texture
                // for clothes and hair made faces' pores show; owner, Dec 2). It keeps the whole
                // frame's.
                let skin = layers.mask(.skin)
                for layer in detailed {
                    guard let mask = layers.mask(layer).map({ layers.minus($0, skin) }) else { continue }
                    amounts.masked = bands.adding(own(layer), mask: mask, to: amounts.masked)
                }
            }
            picture = bands.apply(amounts)
        }
        if let layers {
            if s.unsharpClarity {
                let legacy = s.activeLayers.filter(\.adjustments.usesClarity)
                picture = maskAdjust(picture, layers: layers, of: legacy) { image, a in
                    clarity(image, amount: a.clarity)
                }
            }
            // Skin's Uniformity first, so its Saturation and colour tools move the evened tone.
            // A person's own Uniformity evens toward the same average (all the skin's round each
            // pixel), in their share.
            for (mask, layer) in passes([.uniformity], \.usesUniformity) {
                let skin = layers.mask(layer) ?? mask
                picture = blend(evenSkin(picture, amount: layer.adjustments.uniformity, skin: skin), over: picture, mask: mask)
            }
            picture = maskAdjust(picture, passes: passes([.saturation], \.usesColour)) { image, a in
                Self.colour(image, saturation: a.saturation)
            }
            // Each mask's own wheels, then its colour editor's ranges and Offset (the whole frame's
            // kernel, limited to the mask), on its colour, before the whole frame's.
            let tools = s.activeLayers.filter { $0.adjustments.usesColorTools }
            picture = maskAdjust(picture, layers: layers, of: tools) { image, a in
                ColorStudio.apply(ColorTools.apply(image, grading: a.colorGrading), stock: nil, photo: a.studio)
            }
        }
        if let faces = masks.faces, s.usesFaces {
            picture = faceEnhance(picture, guide: guide, skin: s.faceSkin, blemishes: s.faceBlemishes, eyeWhites: s.faceEyeWhites, iris: s.faceIris,
                                  teeth: s.faceTeeth, lips: s.faceLips, hair: s.faceHairDefinition, hairColor: s.faceHairColor,
                                  brow: s.faceBrowShadow, under: s.faceUnderEyes,
                                  faces: faces, noiseLimit: noiseLimit, people: people)
        }
        return (colourAndEffects(picture, settings: s, refined: refined, monochrome: monochrome), guide)
    }

    /// The refined stock version `s` is on, when it's here and this app can render it.
    public static func refinedStock(_ s: EditSettings) -> StockVersion? {
        s.refinedVersion.flatMap { RefinedStocks.shared.version($0) }.flatMap { $0.isReadable ? $0 : nil }
    }

    /// A mask region's mid-tone (`RegionTones`, measured on Apple's render at the base exposure)
    /// as linear light in a film edit's decode: Standard's curve undone on the grey axis, then
    /// the edit's Exposure.
    static func filmMidtone(_ tones: RegionTones, settings s: EditSettings) -> Double {
        let linear = StockLibrary.standard.map { FilmLight.light(rendering: tones.midtone * 100, stock: $0, exposure: s.baseExposure) }
            ?? SRGB.decode(tones.midtone) / 2
        return linear * pow(2, s.exposure)
    }

    /// Vibrance, Saturation, the colour wheels, the colour editor, halation, grain, straighten and crop,
    /// vignette.
    /// `refined`: the refined stock version `s` is on (`refinedStock`): its tone curves first,
    /// its wheels before the photo's, its colour editor before the photo's, each faded by Intensity.
    static func colourAndEffects(_ image: CIImage, settings s: EditSettings, refined: StockVersion?,
                                 monochrome: Bool) -> CIImage {
        var image = image
        // The stock's own first, so it looks the same under every photo's settings.
        if let refined { image = refined.tones.apply(image, strength: s.stockAmount, film: refined.film) }
        if let refined, !refined.grading.isNeutral {
            image = ColorTools.apply(image, grading: refined.grading.faded(s.stockAmount))
        }
        if abs(s.vibrance) > 0.001 {
            image = image.applyingFilter("CIVibrance", parameters: [kCIInputAmountKey: s.vibrance])
        }
        if abs(s.saturation) > 0.001 {
            image = image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + s.saturation])
        }
        image = ColorTools.apply(image, grading: s.colorGrading)
        // A refined stock's colour settings, faded by Intensity, then the photo's: one pass.
        image = ColorStudio.apply(image, stock: refined?.studio, strength: s.stockAmount, photo: s.studio)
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

    /// How a render is built: `exact` (the still picture, the zoomed view, saves and exports) or
    /// `interactive` (while a slider drags: shortcuts that look nearly the same, several times
    /// faster at large sizes; the exact picture follows on release). docs/render-spike.md.
    public enum Quality: Sendable { case exact, interactive }

    /// The quality of renders built now (`interactive`). Read while the finish is built.
    @TaskLocal public static var quality: Quality = .exact

    /// Builds `render` (`finish`, `render`) with the interactive shortcuts.
    public static func interactive<T>(_ render: () throws -> T) rethrows -> T {
        try $quality.withValue(.interactive, operation: render)
    }

    /// Interactive renders: `upsample` follows edges at no more than this long edge, then
    /// enlarges smoothly.
    static let interactiveUpsampleLongEdge = 1000.0

    /// A small grey map from the analysis, upsampled to `guide`'s size following its edges.
    static func upsample(_ map: CIImage, guide: CIImage, spatialSigma: Double = 3, lumaSigma: Double = 0.12) -> CIImage {
        let e = guide.extent
        let long = max(e.width, e.height)
        let cap = interactiveUpsampleLongEdge
        guard quality == .interactive, long > cap * 1.05 else {
            return guide.applyingFilter("CIEdgePreserveUpsampleFilter", parameters: [
                "inputSmallImage": map,
                "inputSpatialSigma": spatialSigma,
                "inputLumaSigma": lumaSigma,
            ]).cropped(to: e)
        }
        let k = cap / long
        let small = guide.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
        let followed = small.applyingFilter("CIEdgePreserveUpsampleFilter", parameters: [
            "inputSmallImage": map,
            "inputSpatialSigma": spatialSigma,
            "inputLumaSigma": lumaSigma,
        ]).cropped(to: small.extent)
        return followed.clampedToExtent().samplingLinear()
            .transformed(by: CGAffineTransform(scaleX: e.width / small.extent.width, y: e.height / small.extent.height))
            .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
            .cropped(to: e)
    }

    /// Dark-channel-prior dehaze: with haze map d and airlight A, transmission t = 1 − ω·d and
    /// the scene is J = (I − A)/t + A = I·g + A·(1 − g), g = 1/t. Negative amounts blend toward A.
    static func dehaze(_ image: CIImage, amount: Double, analysis: EditAnalysis) -> CIImage {
        // One pass after the haze map's upsample (`dehazeWithFilters` is the same as separate
        // Core Image filters, each its own pass: the reference, and the fallback).
        guard let kernel = dehazeKernel else { return dehazeWithFilters(image, amount: amount, analysis: analysis) }
        let e = image.extent
        let a = analysis.airlight
        let haze = upsample(analysis.darkChannel, guide: image)
        let positive = amount > 0
        let strength = positive ? 0.92 * min(amount, 1) : 0.6 * min(-amount, 1)
        return kernel.apply(extent: e, arguments: [
            image, haze, CIVector(x: 1 / a.x, y: 1 / a.y, z: 1 / a.z), CIVector(x: a.x, y: a.y, z: a.z),
            strength, positive ? 1.0 : 0.0,
        ])?.cropped(to: e) ?? dehazeWithFilters(image, amount: amount, analysis: analysis)
    }

    private static let dehazeKernel = MetalKernels.colorKernels(dehazeSource, label: "Dehaze")["dhApply"]

    static let dehazeSource = """
        #include <CoreImage/CoreImage.h>
        using namespace metal;

        // As dehazeWithFilters: d = min(haze map, own haze = min over channels of colour / A);
        // g = 1 / max(1 − ω·clamp(d, 0, 1), 0.35) to remove haze, 1 − k·d to add it;
        // out = colour·g + A·(1 − g), alpha 1.
        [[stitchable]] float4 dhApply(coreimage::sample_t px, coreimage::sample_t map, float3 inverseA, float3 a,
                                      float strength, float positive) {
            float3 c = px.rgb * inverseA;
            float d = min(map.r, min(c.r, min(c.g, c.b)));
            float g = positive > 0.5 ? 1.0 / max(1.0 - strength * clamp(d, 0.0, 1.0), 0.35) : 1.0 - strength * d;
            return float4(px.rgb * g + a * (1.0 - g), 1.0);
        }
        """

    /// `dehaze` as separate Core Image filters.
    static func dehazeWithFilters(_ image: CIImage, amount: Double, analysis: EditAnalysis) -> CIImage {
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

    /// Each of `edit` (in the edit's order) adjusted by `adjust` inside its mask.
    static func maskAdjust(_ image: CIImage, layers: MaskResolver, of edit: [Mask],
                           adjust: (CIImage, EditSettings.MaskAdjustments) -> CIImage) -> CIImage {
        maskAdjust(image, passes: layers.passes(edit), adjust: adjust)
    }

    /// Region masks laid over one picture. Matted masks (the bright areas, half size) enlarged
    /// plainly; baked masks (`BakedMasks.swift`) as they are at the
    /// reference size, else upsampled once along the picture's edges; a scene map saved before M4
    /// (no baked mask) is fitted here, as then. The person mask is shared: it's a region itself,
    /// and it's taken out of every scene region (Vision's mask is far finer than the scene
    /// model's), so sky edits don't touch someone against the sky. The background is the
    /// subject's inverse.
    struct MaskResolver {
        let masks: EditMasks
        let guide: CIImage
        let person: CIImage?
        /// The scene maps' colour-guided fitting, sharing the picture's part across regions: only
        /// for maps without a baked mask.
        let guided: GuidedMask?

        init(masks: EditMasks, guide: CIImage) {
            self.masks = masks
            self.guide = guide
            person = masks.mattedPerson.map { EditRenderer.heldEnlarged($0, guide: guide) }
                ?? masks.people.map { EditRenderer.heldMask($0.person, guide: guide) }
            guided = masks.needsFitting ? masks.scene?.maps.values.first.flatMap { GuidedMask(guide: guide, gridWidth: $0.extent.width) } : nil
        }

        /// The region's mask with `steps` done (docs/MASKS-PLAN.md M4b); held when the render
        /// holds its maps (`HeldMaps`), each keyed on the measured maps it's made from. With
        /// steps, held as `layer`'s (each layer keeps its own).
        func mask(_ region: MaskRegion, steps: MaskSteps = MaskSteps(), layer: UUID? = nil) -> CIImage? {
            guard masks.has(region) else { return nil }
            // The Background is the Subject inverted: growing it shrinks the Subject.
            if region == .background {
                return mask(.subject, steps: steps.onInverse, layer: layer).map { inverted($0, true) }
            }
            // The people are taken out of a scene region after its steps, so growing it doesn't take
            // them in. Held maps are keyed on the person mask taken out (matted when there is one).
            let people = region.sceneGroup != nil ? masks.mattedPerson ?? masks.people?.person : nil
            let stored = self.stored(region)
            guard !steps.isIdentity else {
                if region.measured == .person { return person }
                if let (image, matted) = stored {
                    guard people != nil else { return lay(image, matted: matted) }
                    return EditRenderer.held("region \(region)\(matted ? " matted" : "")", from: [image, people]) {
                        minus(lay(image, matted: matted), person)
                    }
                }
                guard let fitted = fitted(region) else { return nil }
                return EditRenderer.held("region \(region) less people", from: [fitted, people]) { minus(fitted, person) }
            }
            // One map per layer with steps, made in one go and held under the steps it was made
            // with (a new value replaces it): Choke on the stored mask at its own size, laid over
            // the picture, Feather there, the people out. A map not yet baked: Choke at the picture's size.
            let name = "steps \(layer.map(\.uuidString) ?? region.rawValue)"
            if let (image, matted) = stored {
                return EditRenderer.held(name, from: [image, people], tag: "\(steps)") {
                    let feathered = steps.feathered(EditRenderer.$heldMaps.withValue(nil) { lay(steps.choked(image), matted: matted) })
                    return people == nil ? feathered : minus(feathered, person)
                }
            }
            guard let fitted = fitted(region) else { return nil }
            return EditRenderer.held(name, from: [fitted, people], tag: "\(steps)") {
                let feathered = steps.feathered(steps.choked(fitted))
                return people == nil ? feathered : minus(feathered, person)
            }
        }

        /// A region's own mask as kept (its size, not the picture's), and whether it's matted
        /// (the bright areas and the Subject, half size). Nil for a scene map not yet baked.
        private func stored(_ region: MaskRegion) -> (CIImage, matted: Bool)? {
            switch region.measured {
            case .person:
                if let matted = masks.mattedPerson { return (matted, true) }
                return masks.people.map { ($0.person, false) }
            case .skin: return masks.people.map { ($0.skin, false) }
            case .subject:
                if let matted = masks.mattedSubject { return (matted, true) }
                return masks.subject.map { ($0.subject, false) }
            default:
                guard let group = region.sceneGroup else { return nil }
                if let matted = masks.matted[group] { return (matted, true) }
                return masks.baked[group].map { ($0, false) }
            }
        }

        /// A stored mask laid over the picture: a matted one enlarged plainly, the rest along the
        /// picture's edges (as they are at the reference size). Held, keyed on `image`.
        private func lay(_ image: CIImage, matted: Bool) -> CIImage {
            matted ? EditRenderer.heldEnlarged(image, guide: guide) : EditRenderer.heldMask(image, guide: guide)
        }

        /// A scene map saved before M4 (no baked mask), fitted here as then, held.
        private func fitted(_ region: MaskRegion) -> CIImage? {
            guard let group = region.sceneGroup, let map = masks.scene?.maps[group] else { return nil }
            return EditRenderer.held("region \(region) fitted", from: [map]) {
                EditRenderer.masksFitted.add(1, ordering: .relaxed)
                return EditRenderer.fitScene(region, map: map, guided: guided, guide: guide)
            }
        }

        /// The one resolver (docs/MASKS-PLAN.md M3, M5): a layer's mask, its selections combined
        /// in order, each with its steps done and inverted if it says so. The editor, Show Mask and
        /// export all take a layer's mask from here. A later selection not found in this photo is
        /// empty; without the first there's no mask. A combination of found masks is held like they
        /// are (`HeldMaps`), so it's made again only when one of them is; one with a gradient is
        /// made as it's drawn, inline.
        func mask(_ layer: Mask) -> CIImage? {
            // Without the first there's no mask; a later one not found is empty, still inverted
            // and joined as it says (an intersect with it leaves nothing).
            guard let own = uninverted(layer.selections[0], key: layer.id) else { return nil }
            let found = [(layer.selections[0], own)] + layer.selections.dropFirst().map { s in
                (s, uninverted(s, key: s.id) ?? Self.nothing)
            }
            let first = found[0]
            func combination() -> CIImage {
                found.dropFirst().reduce(inverted(first.1, first.0.inverted)) {
                    combined($0, inverted($1.1, $1.0.inverted), $1.0.mode)
                }
            }
            // Not held with a gradient (drawn inline) or a stroke being painted (new every move).
            guard found.count > 1, !layer.selections.contains(where: { s in
                s.gradient != nil || s.brush?.file.map(DrawnMasks.isLive) == true
            }) else { return combination() }
            // Held on the selections as their own maps are held (not inverted: that makes a new
            // image every time), their inversions and modes in the tag.
            let tag = found.map { "\($0.0.mode.rawValue)\($0.0.inverted ? "~" : "")" }.joined(separator: " ")
            return EditRenderer.held("selections \(layer.id)", from: found.map(\.1), tag: tag, combination)
        }

        /// An empty mask, the same image every render (so a combination with it is held).
        static let nothing = CIImage(color: .black)

        /// `nothing` over `extent`: the same image for the same extent every render (a brush with
        /// nothing painted yet, so a combination with it is held).
        static func nothing(in extent: CGRect) -> CIImage {
            emptyLock.withLock {
                if let kept = empties.first(where: { $0.extent == extent }) { return kept }
                let image = nothing.cropped(to: extent)
                empties = Array(([image] + empties).prefix(4))
                return image
            }
        }
        private nonisolated(unsafe) static var empties: [CIImage] = []
        private static let emptyLock = NSLock()

        /// One selection's mask (held under `key`) before it's inverted, which the selection does
        /// when `inverted`. An auto mask's with its steps done: the Background (the Subject
        /// inverted) is the Subject with them done on the inverse. A gradient drawn at this
        /// decode's size, not held: a few per-pixel filters, cheaper inline than a bitmap made
        /// again on every frame of a handle drag. A brush's pixels (`DrawnMasks`; nil when they
        /// aren't here) scaled plainly over the decode, held once saved. A smart selection's the
        /// same (its matte once done), with its steps, held.
        private func uninverted(_ selection: MaskSelection, key: UUID) -> CIImage? {
            switch selection.source {
            case .gradient(let gradient):
                return gradient.image(in: guide.extent)
            case .brush(let brush):
                guard let file = brush.file else { return Self.nothing(in: guide.extent) }
                guard let pixels = DrawnMasks.shared.image(file) else { return nil }
                // Lanczos can ring past 0…1.
                func laid() -> CIImage { EditRenderer.enlarged(pixels, guide: guide).applyingFilter("CIColorClamp") }
                // A stroke being painted is new with every move: not held.
                return DrawnMasks.isLive(file) ? laid() : EditRenderer.held("brush \(key)", from: [pixels], laid)
            case .selected(let selected):
                guard let file = selected.shown else { return Self.nothing(in: guide.extent) }
                guard let pixels = DrawnMasks.shared.image(file) else { return nil }
                // As a found mask's: Choke at its own size, laid over the picture, Feather there.
                let steps = selection.steps
                return EditRenderer.held("selected \(key)", from: [pixels], tag: "\(steps)") {
                    steps.feathered(EditRenderer.enlarged(steps.choked(pixels), guide: guide).applyingFilter("CIColorClamp"))
                }
            case .auto(let ref):
                let steps = selection.region == .background ? selection.steps.onInverse : selection.steps
                return mask(ref.kind, steps: steps, layer: key)
            }
        }

        /// Each of `layers` with its mask, those whose mask is found.
        func passes(_ layers: [Mask]) -> [(mask: CIImage, layer: Mask)] {
            layers.compactMap { layer in mask(layer).map { ($0, layer) } }
        }

        /// `mask` inverted when `invert`.
        func inverted(_ mask: CIImage, _ invert: Bool) -> CIImage {
            invert ? mask.applyingFilter("CIColorInvert").cropped(to: guide.extent) : mask
        }

        /// `mask` joined by `other` as `mode` says: the larger of the two, `mask` less `other`, or
        /// the two multiplied.
        func combined(_ mask: CIImage, _ other: CIImage, _ mode: MaskSelection.Mode) -> CIImage {
            switch mode {
            case .add:
                return mask.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: other]).cropped(to: guide.extent)
            case .subtract:
                return minus(mask, other)
            case .intersect:
                return mask.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: other]).cropped(to: guide.extent)
            }
        }

        /// `mask` less `other` (as it is without one).
        func minus(_ mask: CIImage, _ other: CIImage?) -> CIImage {
            guard let other else { return mask }
            return mask.applyingFilter("CIMultiplyCompositing", parameters: [
                kCIInputBackgroundImageKey: other.applyingFilter("CIColorInvert"),
            ]).cropped(to: guide.extent)
        }
    }

    /// A region's mask at `guide`'s size (for Show Mask). Nil if the region wasn't found.
    public static func maskImage(_ region: MaskRegion, masks: EditMasks, guide: CIImage) -> CIImage? {
        MaskResolver(masks: masks, guide: guide).mask(region)
    }

    /// Several regions' masks, in order, sharing one set of layers. Regions not found are left out.
    public static func maskImages(_ regions: [MaskRegion], masks: EditMasks, guide: CIImage) -> [(MaskRegion, CIImage)] {
        let layers = MaskResolver(masks: masks, guide: guide)
        return regions.compactMap { region in layers.mask(region).map { (region, $0) } }
    }

    /// Clarity as edits up to version 12 made it (`EditSettings.unsharpClarity`; since, `DetailBands`).
    /// −1…1: local contrast at about 1% of the frame's long edge (so preview and output
    /// match), on the sRGB-encoded picture so it acts evenly from shadows to highlights. Positive
    /// adds structure (an unsharp mask that wide); negative softens it toward that blur.
    static func clarity(_ image: CIImage, amount: Double) -> CIImage {
        let e = image.extent
        guard abs(amount) > 0.001, !e.isInfinite, e.width >= 1, e.height >= 1 else { return image }
        let radius = max(e.width, e.height) * 0.01
        let encoded = image.applyingFilter("CILinearToSRGBToneCurve").clampedToExtent()
        let adjusted: CIImage
        if amount > 0 {
            adjusted = encoded.applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: radius, kCIInputIntensityKey: 0.9 * min(amount, 1),
            ])
        } else {
            // CIUnsharpMask takes no negative intensity: fade toward the blur instead.
            let blur = encoded.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
            adjusted = encoded.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: blur, kCIInputTimeKey: 0.7 * min(-amount, 1),
            ])
        }
        return adjusted.applyingFilter("CISRGBToneCurveToLinear").cropped(to: e)
    }

    /// `light` (decoded at the edit's white balance, `asShot` where it has none) as if decoded at
    /// a region's own (`MaskAdjustments.temperature`, `tint`).
    static func lightBalance(_ light: CIImage, adjustments a: EditSettings.MaskAdjustments, settings s: EditSettings,
                             asShot: EditMasks.WhiteBalance) -> CIImage {
        let edit = (kelvin: s.temperature ?? asShot.kelvin, tint: s.tint ?? asShot.tint)
        let region = (kelvin: Source.kelvin(edit.kelvin, miredOffset: a.temperature * Source.temperatureSliderMireds),
                      tint: edit.tint + a.tint * Source.tintSliderUnits)
        return whiteBalance(light, from: edit, to: region)
    }

    /// Saturation, −1…1.
    static func colour(_ image: CIImage, saturation: Double) -> CIImage {
        guard abs(saturation) > 0.001 else { return image }
        return image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + 0.6 * saturation])
    }

    /// Face Enhance, amounts 0…1, each part in its own mask (laid over the picture along its
    /// edges, like the other masks). `skin`: red patches evened out, keeping pores, light and the
    /// face's shape; `blemishes`: small red spots healed (`smoothSkin`, `Blemishes`), in the
    /// faces' skin (heads and necks, `FaceParts.with(skin:)`). `eyeWhites`: lose colour (red) and brighten; `iris`: gains
    /// colour and fine contrast. `teeth`: lose colour (yellow) and brighten. `lips`: gain
    /// colour. `hair`: its Definition (Texture, Sharpening and Clarity); `hairColor`: richer (more colour, darker tones deepened). `brow`, `under`: Brow Shadow and Under Eyes, the skin round the eyes evened toward
    /// the skin round it, Under Eyes' creases with it (`EyeShadows`), first, so the skin's smoothing evens what they lift.
    /// Sizes follow the faces' median width at this rendering's scale; only the faces'
    /// surroundings are worked on.
    static func faceEnhance(_ image: CIImage, guide: CIImage, skin: Double, blemishes: Double = 0, eyeWhites: Double, iris irisAmount: Double,
                            teeth: Double, lips: Double, hair: Double = 0, hairColor: Double = 0, brow: Double = 0,
                            under: Double = 0, faces: FaceParts, noiseLimit: Double = 1, people: PortraitPasses? = nil) -> CIImage {
        func clamp(_ v: Double) -> Double { min(max(v, 0), 1) }
        // Each pass once per class of people (`PortraitPasses`); without people of their own, once.
        typealias Class = PortraitPasses.Class
        func classes(_ controls: [PortraitControl]) -> [Class] { people?.classes(controls) ?? [Class(faces: nil, values: [:])] }
        func cut(_ mask: CIImage, _ c: Class, _ all: [Class]) -> CIImage { people?.mask(mask, for: c, in: all) ?? mask }
        func amount(_ c: Class, _ control: PortraitControl, _ all: Double) -> Double { clamp(c.values[control] ?? all) }
        let parts: [PortraitControl] = [.faceSkin, .faceBlemishes, .faceEyeWhites, .faceIris, .faceTeeth, .faceLips]
        let someoneOwn = people?.settings.overrides { parts.contains($0) } ?? false

        // Hair reaches past the faces' surroundings (long hair), so it's done on the whole picture.
        var image = image
        if let small = faces.mask(.hair) {
            let all = classes([.faceHairDefinition, .faceHairColor])
            for c in all {
                let hair = amount(c, .faceHairDefinition, hair), hairColor = amount(c, .faceHairColor, hairColor)
                guard hair + hairColor > 0.001 else { continue }
                image = heldForFaces(image)
                let t = DetailTuning.self
                let a = EditSettings.MaskAdjustments(clarity: t.hairClarity * hair, texture: t.hairTexture * hair,
                                                     sharpening: t.hairSharpening * hair)
                let defined = hair > 0.001 ? DetailBands(image, using: [a], noiseLimit: noiseLimit).map { $0.apply(a, darkShare: t.hairDarkShare) } : image
                if let defined {
                    var rich = colour(defined, saturation: t.hairSaturation * hairColor)
                    if hairColor > 0.001 {
                        rich = rich.applyingFilter("CIGammaAdjust", parameters: ["inputPower": 1 + t.hairDeepen * hairColor])
                    }
                    image = blend(rich, over: image, mask: cut(heldMask(small, guide: guide), c, all))
                }
            }
        }
        // Brow Shadow and Under Eyes are measured per face: each face's own amounts in its pass.
        var eyes: ((Int) -> (brow: Double, under: Double))?
        if let p = people {
            eyes = { face in (p.people[face]?[.faceBrowShadow] ?? brow, p.people[face]?[.faceUnderEyes] ?? under) }
        }
        image = EyeShadows.apply(image, guide: guide, faces: faces, brow: brow, under: under, each: eyes)
        guard clamp(skin) + clamp(blemishes) + clamp(eyeWhites) + clamp(irisAmount) + clamp(teeth) + clamp(lips) > 0.001 || someoneOwn,
              let anyMask = faces.masks.values.first, !faces.faces.isEmpty else { return image }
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
        func mask(_ part: FaceParts.Part) -> CIImage? { faces.mask(part).map { heldMask($0, guide: guide) } }
        func saturated(_ img: CIImage, _ amount: Double) -> CIImage {
            img.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + amount])
        }
        func whitened(_ img: CIImage, saturation: Double, ev: Double) -> CIImage {
            saturated(img, -saturation).applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev])
        }
        var out = image

        // Faces too small to smooth are judged in the picture (the fixed decode), not this
        // rendering, so the preview and the full-size save agree.
        if pictureFaceWidth >= 40, let small = faces.mask(.skin) {
            let picture = small.extent
            let all = classes([.faceSkin, .faceBlemishes])
            // The faces of every class but All's: All's heals the rest.
            let others = all.dropFirst().reduce(into: IndexSet()) { $0.formUnion($1.faces ?? []) }
            var found: [Blemishes.Grid]?
            for c in all {
                let skin = amount(c, .faceSkin, skin), blemishes = amount(c, .faceBlemishes, blemishes)
                guard skin + blemishes > 0.001 else { continue }
                // Blemishes are found once over the whole frame and kept with the faces, as the eye
                // shadows are (`EyeShadows.apply`), then laid at this rendering's size.
                var heal: CIImage?
                if blemishes > 0.001 {
                    let wholeFrame = heldMaps.map { $0.rect.contains(guide.extent.insetBy(dx: 1, dy: 1)) } ?? true
                    let grids = found ?? faces.kept.blemishes(wholeFrame: wholeFrame) {
                        heldObject("blemishes", from: [small]) { Blemishes.measure(faces, guide: guide, picture: picture) }
                    }
                    found = grids
                    for grid in grids where c.faces?.contains(grid.face) ?? !others.contains(grid.face) {
                        let place = EyeShadows.placement(origin: grid.origin, scale: grid.scale, width: grid.width, height: grid.height,
                                                         picture: picture, render: guide.extent)
                        let map = lumaImage(grid.heal, width: grid.width, height: grid.height)
                            .transformed(by: place.transform).cropped(to: place.rect)
                        heal = heal.map { map.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: $0]) } ?? map
                    }
                    heal = heal.map { $0.composited(over: CIImage(color: .black).cropped(to: e)).cropped(to: e) }
                }
                if skin > 0.001 || heal != nil {
                    out = heldForFaces(out, area: region)
                    let m = heldMask(small, guide: guide)
                    let reach = faceWidth * 0.01
                    let core = held("face skin edge", from: [small]) {
                        let core = skinCore(small, reach: reach / scale)
                        return core.extent == guide.extent ? core : upsample(core, guide: guide)
                    }
                    out = blend(smoothSkin(out, faceWidth: faceWidth, amount: skin, blemishes: blemishes, heal: heal, skin: m),
                                over: out, mask: cut(core, c, all))
                }
            }
        }
        /// One part's pass per class: `adjust` with the class's amount, in the part's mask.
        func part(_ p: FaceParts.Part, _ control: PortraitControl, _ allAmount: Double, _ adjust: (CIImage, Double) -> CIImage) {
            let all = classes([control])
            guard let m = mask(p) else { return }
            for c in all {
                let a = amount(c, control, allAmount)
                guard a > 0.001 else { continue }
                out = blend(adjust(out, a), over: out, mask: cut(m, c, all))
            }
        }
        part(.lips, .faceLips, lips) { saturated($0, 0.35 * $1) }
        part(.iris, .faceIris, irisAmount) { img, a in
            saturated(img, 0.6 * a).applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: max(faceWidth * 0.01, 0.8), kCIInputIntensityKey: a,
            ]).cropped(to: e)
        }
        part(.eyeWhites, .faceEyeWhites, eyeWhites) { whitened($0, saturation: 0.8 * $1, ev: 0.4 * $1) }
        part(.teeth, .faceTeeth, teeth) { whitened($0, saturation: 0.85 * $1, ev: 0.5 * $1) }
        return out.cropped(to: region).composited(over: image)
    }

    /// Encoded log: (log2(v + toe) + 14) / 16, so the working range sits in 0…1 for the curves;
    /// and back. The toe (2⁻⁸, ~5 % grey) keeps the curve from going steep near black, where the
    /// sampled curves' interpolation would darken deep shadows on the way through (patches
    /// there count a little less as stops).
    private static let logToe = pow(2.0, -8.0)
    private static let toLog = curveSamples(count: 8192, domain: ToneCurve.maxValue) { v in (log2(max(v, 0) + logToe) + 14) / 16 }
    private static let fromLog = curveSamples(count: 4096, domain: 1.2) { v in max(pow(2, v * 16 - 14) - logToe, 0) }

    /// Smooth Skin's take: of redness (encoded stops, offset 0.5) above the skin's average, from
    /// `evenFrom` stops, all of it by `evenTo`, × `evenShare`; of paler than average,
    /// `paleShare`. Scaled by the amount afterwards (it's linear in it).
    private static let evenTake = curveSamples(count: 8192, domain: 1) { v in
        let T = BlemishTuning.self, d = (v - 0.5) * 16, up = max(d, 0)
        return 0.5 + (up * ramp(up, T.evenFrom, T.evenTo) * T.evenShare + min(d, 0) * T.paleShare) / 16
    }

    /// blur(x · weight) / blur(weight) at `sigma`: `x`'s average over `weight` alone (the skin's),
    /// so a jacket or the background never pulls it. Core Image's divide clips at 1, so the
    /// quotient (0…~1: encoded stops) is taken at 0.9 and scaled back.
    static func maskedAverage(_ x: CIImage, weight: CIImage, sigma: Double) -> CIImage {
        let num = channelMatrix(x.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: weight]),
                                scale: SIMD3(repeating: 0.9)).applyingGaussianBlur(sigma: sigma)
        let den = channelMatrix(weight.applyingGaussianBlur(sigma: sigma), scale: SIMD3(repeating: 1), bias: SIMD3(repeating: 0.001))
        return channelMatrix(den.applyingFilter("CIDivideBlendMode", parameters: [kCIInputBackgroundImageKey: num]),
                             scale: SIMD3(repeating: 1 / 0.9))
    }

    /// Smooth Skin and Blemishes, in stops (log2), so a patch stands out the same in shadow and
    /// light (tools/skin-smoothing, docs/PORTRAIT-PLAN.md):
    ///
    /// - Smooth Skin (`amount`): skin's colour is melanin and haemoglobin (`Blemishes`); only
    ///   haemoglobin is evened, against the skin's own average round it (`evenWide` × the face's
    ///   width, `skin` alone), finer than `evenFine` (pores) kept. Raised redness (red patches, a
    ///   flush) is taken away almost entirely; paler than average a little. Only colour moves:
    ///   haemoglobin's direction has no light in it, so the face's shading, shape and relief stay
    ///   as they were.
    /// - Blemishes (`blemishes`, where `heal` says, 0…1 at this rendering's size): the spots'
    ///   light and colour filled in from the clean skin round them (`ring`), with pore-sized
    ///   texture put back so they don't read as flat patches.
    static func smoothSkin(_ image: CIImage, faceWidth: Double, amount a: Double, blemishes b: Double = 0,
                           heal: CIImage? = nil, skin: CIImage) -> CIImage {
        let T = BlemishTuning.self, e = image.extent
        let a = min(max(a, 0), 1), b = min(max(b, 0), 1)
        let log = applyCurve(toLog, to: image, domain: ToneCurve.maxValue, colorSpace: linearSRGB)
        let m = skin.clampedToExtent()
        /// a − b + bias, alpha reset.
        func difference(_ a: CIImage, _ b: CIImage, bias: Double = 0) -> CIImage {
            channelMatrix(a, scale: SIMD3(repeating: 1), bias: SIMD3(repeating: bias))
                .applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: channelMatrix(b, scale: SIMD3(repeating: -1))])
                .cropped(to: e).settingAlphaOne(in: e)
        }
        var evened = log
        if a > 0.001 {
            // Haemoglobin (encoded: stops / 16, the rows sum to 0), offset 0.5, in every channel.
            let row = Blemishes.haemoglobinRow, v = CIVector(x: row.x, y: row.y, z: row.z, w: 0)
            let hb = log.clampedToExtent().applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": v, "inputGVector": v, "inputBVector": v,
                "inputBiasVector": CIVector(x: 0.5, y: 0.5, z: 0.5, w: 0),
            ])
            let fine = faceWidth * T.evenFine
            let detail = fine >= 0.5 ? hb.applyingGaussianBlur(sigma: fine) : hb
            let mid = difference(detail, maskedAverage(hb, weight: m, sigma: max(faceWidth * T.evenWide, 1)), bias: 0.5)
            let take = applyCurve(evenTake, to: mid, domain: 1, colorSpace: linearSRGB)
            // Each channel moved by −amount × take along haemoglobin's direction.
            let k = -a * Blemishes.haemoglobin
            evened = difference(log, channelMatrix(take, scale: -k, bias: k * 0.5))
        }
        if b > 0.001, let heal {
            let spots = heal.clampedToExtent()
            // The skin a spot heals from: not the spots themselves (with a margin), not off the skin.
            let keep = channelMatrix(spots, scale: SIMD3(repeating: -1.5), bias: SIMD3(repeating: 1))
                .applyingFilter("CIColorClamp")
                .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: m])
            let source = evened.clampedToExtent()
            let around = maskedAverage(source, weight: keep, sigma: max(faceWidth * T.ring, 2))
            let t = faceWidth * T.texture
            let texture = t >= 0.3 ? difference(source, source.applyingGaussianBlur(sigma: t)) : nil
            let filled = texture.map {
                around.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: $0]).cropped(to: e).settingAlphaOne(in: e)
            } ?? around.cropped(to: e).settingAlphaOne(in: e)
            evened = blend(filled, over: evened, mask: channelMatrix(spots, scale: SIMD3(repeating: b)).cropped(to: e))
        }
        return applyCurve(fromLog, to: evened, domain: 1.2, colorSpace: linearSRGB)
    }

    /// Skin's Uniformity's reach, as shares of the picture's long edge (so the preview and the
    /// full-size save agree): colour finer than `uniformityFine` (pores, freckles) is kept;
    /// the average it's pulled toward is the skin's round it at `uniformityWide`, wide enough to
    /// take in a face and the hands or neck beside it, not so wide that two people stood apart
    /// share one tone. Starting values, to tune on the samples.
    static let uniformityFine = 0.004, uniformityWide = 0.1

    /// Skin's Uniformity, `amount` 0…1: each pixel's colour (its channels' departure from their
    /// mean, in stops: no light in it, so shape and shading stay) pulled toward the skin's own
    /// average round it, blur(log · skin) / blur(skin) at `uniformityWide`, so the background
    /// and clothes never pull it. Unlike Smooth Skin (`smoothSkin`), which takes away only the
    /// small patches that stand out on faces, it moves every departure by the same share, on all
    /// the skin. The average is smooth, so it's worked out small.
    static func evenSkin(_ image: CIImage, amount a: Double, skin: CIImage) -> CIImage {
        let a = min(max(a, 0), 1), e = image.extent
        let long = Double(max(e.width, e.height))
        guard a > 0.001, long > 0 else { return image }
        let log = applyCurve(toLog, to: image, domain: ToneCurve.maxValue, colorSpace: linearSRGB)
        let clamped = log.clampedToExtent()
        let fine = long * uniformityFine, wide = long * uniformityWide
        let detail = fine >= 0.5 ? clamped.applyingGaussianBlur(sigma: fine) : clamped
        // Blurred at `wide` on a copy shrunk so the blur is about 8 pixels, then enlarged back.
        let k = min(1, 8 / wide)
        let origin = CGAffineTransform(translationX: -e.minX, y: -e.minY)
        func wideBlur(_ x: CIImage) -> CIImage {
            let small = x.cropped(to: e).transformed(by: origin)
                .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
            return small.clampedToExtent().applyingGaussianBlur(sigma: wide * k)
                .transformed(by: CGAffineTransform(scaleX: 1 / k, y: 1 / k).concatenating(origin.inverted()))
        }
        // Core Image's divide clips at 1, so the quotient (encoded stops, 0…~1) is taken at 0.9
        // and scaled back, as in `smoothSkin`.
        let m = skin.clampedToExtent()
        let num = wideBlur(channelMatrix(clamped.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: m]),
                                         scale: SIMD3(repeating: 0.9)))
        let den = channelMatrix(wideBlur(m), scale: SIMD3(repeating: 1), bias: SIMD3(repeating: 0.001))
        let average = channelMatrix(den.applyingFilter("CIDivideBlendMode", parameters: [kCIInputBackgroundImageKey: num]),
                                    scale: SIMD3(repeating: 1 / 0.9))
        // (detail − average), less its mean over the channels (I − J/3), times the amount: the
        // colour to take away.
        let third = 1 / 3.0
        let pull = detail.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: channelMatrix(average, scale: SIMD3(repeating: -1))])
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 2 * third * a, y: -third * a, z: -third * a, w: 0),
                "inputGVector": CIVector(x: -third * a, y: 2 * third * a, z: -third * a, w: 0),
                "inputBVector": CIVector(x: -third * a, y: -third * a, z: 2 * third * a, w: 0),
            ])
        let evened = log.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: channelMatrix(pull, scale: SIMD3(repeating: -1))])
            .cropped(to: e).settingAlphaOne(in: e)
        return applyCurve(fromLog, to: evened, domain: 1.2, colorSpace: linearSRGB)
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

    /// The lens's distortion undone (`LensDistortion`), Straighten, Vertical and Horizontal
    /// (`Upright`), crop, then mirror and quarter turns.
    public static func geometry(_ image: CIImage, settings s: EditSettings) -> CIImage {
        var image = image
        let extent = image.extent
        if let warp = LensDistortion.Warp(settings: s, extent: extent) {
            image = warp.apply(image)
        }
        if let upright = Upright(extent: extent, settings: s) {
            image = upright.apply(to: image).cropped(to: extent)
        }
        let c = s.crop.clamped
        if !c.isFull {
            image = image.cropped(to: c.rect.denormalized(in: image.extent).integral)
        }
        if s.mirrored { image = image.oriented(.upMirrored) }
        switch s.rotation {
        case 1: image = image.oriented(.right)   // a quarter turn clockwise
        case 2: image = image.oriented(.down)
        case 3: image = image.oriented(.left)
        default: break
        }
        let e = image.extent
        return image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
    }

    /// The point in the decoded picture (normalized, top-left origin) that shows at `point` in
    /// the finished one: undoes the quarter turns and mirror, the crop (when `cropShown`), the
    /// straighten, Vertical and Horizontal, and the lens's distortion.
    public static func decodedPoint(_ point: CGPoint, settings s: EditSettings, size: CGSize,
                                    cropShown: Bool) -> CGPoint {
        var p = s.unorientedPoint(point)
        if cropShown {
            let c = s.crop.clamped
            p = CGPoint(x: c.x + p.x * c.width, y: c.y + p.y * c.height)
        }
        guard size.width > 0, size.height > 0 else { return p }
        let frame = CGRect(origin: .zero, size: size)
        var back = CGPoint(x: p.x * size.width, y: (1 - p.y) * size.height)
        if let upright = Upright(extent: frame, settings: s) { back = upright.unapply(back) }
        if let warp = LensDistortion.Warp(settings: s, extent: frame) { back = warp.source(back) }
        return CGPoint(x: back.x / size.width, y: 1 - back.y / size.height)
    }

    /// `decodedPoint` undone: where a point of the decoded picture (normalized, top-left origin)
    /// shows in the finished one (or the uncropped one when not `cropShown`); outside 0…1 when
    /// it's cropped away. For drawing on the picture what's kept in the decode's coordinates (a
    /// gradient's handles).
    public static func shownPoint(_ point: CGPoint, settings s: EditSettings, size: CGSize, cropShown: Bool) -> CGPoint {
        shownPoints([point], settings: s, size: size, cropShown: cropShown)[0]
    }

    /// `shownPoint` for several points, the straightening worked out once.
    public static func shownPoints(_ points: [CGPoint], settings s: EditSettings, size: CGSize, cropShown: Bool) -> [CGPoint] {
        let frame = CGRect(origin: .zero, size: size)
        let sized = size.width > 0 && size.height > 0
        let upright = sized ? Upright(extent: frame, settings: s) : nil
        let warp = sized ? LensDistortion.Warp(settings: s, extent: frame) : nil
        let c = s.crop.clamped
        return points.map { point in
            var p = point
            if sized {
                var q = CGPoint(x: p.x * size.width, y: (1 - p.y) * size.height)
                if let warp { q = warp.output(q) }
                if let upright { q = upright.apply(q) }
                p = CGPoint(x: q.x / size.width, y: 1 - q.y / size.height)
            }
            if cropShown {
                p = CGPoint(x: (p.x - c.x) / max(c.width, 1e-6), y: (p.y - c.y) / max(c.height, 1e-6))
            }
            return s.orientedPoint(p)
        }
    }

    /// The whole edit at `scale`. Measures what the edit needs that isn't given (or was measured
    /// for other settings): the analysis per decode, the masks per base exposure.
    public static func render(_ source: Source, settings: EditSettings, scale: Double = 1,
                              analysis: EditAnalysis? = nil, masks: EditMasks? = nil) throws -> CIImage {
        // With masks, the decode is held in memory, as the zoomed view holds its own: each map laid
        // over it is made in a render of its own and would decode the RAW again (docs/MASKS-PLAN.md,
        // "Export (Dec 8)").
        let decoded = try decode(source, settings: settings, scale: scale)
        let hold = settings.needsMasks
        return try $holdsPictureForFaces.withValue(hold) {
            try render(source, decoded: hold ? AutoAdjust.Scene.held(decoded) : decoded, settings: settings,
                       analysis: analysis, masks: masks)
        }
    }

    /// Whether Face Enhance holds in memory what it reads more than once (export: a render of its
    /// own). Core Image keeps no intermediates, so each read renders every layer under it again.
    /// Not for the editor's renders, which would pay a render more on every frame.
    @TaskLocal static var holdsPictureForFaces = false

    /// `image` held in memory when `holdsPictureForFaces`; `area` only (laid over the rest) when given.
    static func heldForFaces(_ image: CIImage, area: CGRect? = nil) -> CIImage {
        guard holdsPictureForFaces, !image.extent.isInfinite else { return image }
        guard let area else { return AutoAdjust.Scene.held(image) }
        return AutoAdjust.Scene.held(image.cropped(to: area)).composited(over: image)
    }

    /// `render` from a decode already made (`decode` with these settings), e.g. one held in
    /// memory (`ZoomedRender`).
    public static func render(_ source: Source, decoded: CIImage, settings: EditSettings,
                              analysis: EditAnalysis? = nil, masks: EditMasks? = nil) throws -> CIImage {
        var analysis = analysis.flatMap { $0.matches(settings) ? $0 : nil }
        if analysis == nil, EditAnalysis.isNeeded(for: settings) {
            analysis = try EditAnalysis.analyze(source, settings: settings)
        }
        // Masks come from the photo's reference decode, whatever the edit, so given ones do,
        // unless measured without the scene (or subject) an edit uses.
        var masks = masks
        if settings.usesScene, masks?.scene == nil, masks?.sceneError == nil { masks = nil }
        if settings.usesSubject, masks?.subject == nil { masks = nil }
        if masks == nil, settings.needsMasks {
            masks = try EditMasks.measure(source, scene: settings.usesScene,
                                          faces: settings.needsFaceParts, subject: settings.usesSubject)
        }
        // Masks held over this decode as the editor holds them over its own (8 bits each,
        // `HeldMaps`), so export blends with the editor's very weights (docs/MASKS-PLAN.md M3).
        let maps = heldMaps ?? (masks != nil && settings.needsMasks ? HeldMaps(rect: decoded.extent) : nil)
        return $heldMaps.withValue(maps) {
            finish(decoded, settings: settings, analysis: analysis, masks: masks, noise: source.frameNoise)
        }
    }

    // MARK: Helpers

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
            return greyRatios(rgb)
        }
        return solveNeutral(from: source.temperature(of: settings), tint: source.tint(of: settings), ratios)
    }

    /// How far `rgb` (linear) is from grey: log(R/G) and log(B/G), 0 for grey. Nil unless every
    /// channel is positive.
    static func greyRatios(_ rgb: SIMD3<Double>) -> SIMD2<Double>? {
        guard rgb.min() > 0 else { return nil }
        return SIMD2(log(rgb.x / rgb.y), log(rgb.z / rgb.y))
    }

    /// The temperature and tint where `ratios` (a grey's log(R/G) and log(B/G) at a white
    /// balance; nil where it can't be measured) are both 0, from `t0`, `tint0`: Newton steps
    /// from a finite-difference Jacobian, then Broyden updates.
    static func solveNeutral(from t0: Double, tint tint0: Double,
                             _ ratios: (Double, Double) -> SIMD2<Double>?) -> (temperature: Double, tint: Double)? {
        var t = t0, tint = tint0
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

    /// `rect` of `image` drawn into memory now, as an 8-bit Display P3 CGImage (not when first
    /// shown, as `createCGImage` may): the draw's time is the render's, and a stale one can be
    /// let go before it. Core Image can't stop a draw under way; drawing in bands to stop between
    /// them cost about 50 % more on a Mac (each band works out the wide blurs again, Dec 14).
    public static func cgImage(_ image: CIImage, rect: CGRect, context: CIContext = context) -> CGImage? {
        let r = rect.integral
        guard r.width >= 1, r.height >= 1, r.width.isFinite, r.height.isFinite else { return nil }
        let width = Int(r.width), height = Int(r.height), rowBytes = width * 4
        guard let data = CFDataCreateMutable(nil, rowBytes * height) else { return nil }
        CFDataSetLength(data, rowBytes * height)
        guard let base = CFDataGetMutableBytePtr(data) else { return nil }
        draw(image, toBitmap: base, rowBytes: rowBytes, bounds: r, format: .RGBA8, colorSpace: displayP3, context: context)
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                       space: displayP3, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Renders the full-resolution edit as a 10-bit Display P3 HEIC carrying `source`'s EXIF,
    /// TIFF and GPS metadata, orientation 1. `analysis` and `masks`: as `render` takes them.
    public static func writeHEIC(_ source: Source, settings: EditSettings, analysis: EditAnalysis? = nil,
                                 masks: EditMasks? = nil, to out: URL, quality: Double = 0.9) throws {
        let image = try render(source, settings: settings, analysis: analysis, masks: masks)
        try writeExport(image, metadataFrom: source.url, to: out, format: .heic, quality: quality)
    }

    /// Writes a finished image as a file: JPEG as 8-bit Display P3, HEIC as 10-bit, with
    /// `source`'s metadata (orientation 1; GPS only with `keepLocation`). `longEdge` scales it
    /// down (Lanczos) to that many pixels on its long side; never up.
    public static func writeExport(_ image: CIImage, metadataFrom source: URL, to out: URL,
                                   format: ExportPreset.Format, quality: Double,
                                   longEdge: Int? = nil, keepLocation: Bool = true) throws {
        try writeExport(rendering: { image }, metadataFrom: source, to: out, format: format, quality: quality,
                        longEdge: longEdge, keepLocation: keepLocation)
    }

    /// `writeExport` of the picture `make` builds, built and drawn in a scope of its own. A JPEG
    /// is drawn into memory (8-bit) first, and everything it was made from (the held decode, maps
    /// and picture: several times its 8-bit pixels at full size) is let go before the encode, so
    /// they and the encoder's buffers are never in memory together.
    static func writeExport(rendering make: () throws -> CIImage, metadataFrom source: URL, to out: URL,
                            format: ExportPreset.Format, quality: Double,
                            longEdge: Int? = nil, keepLocation: Bool = true) throws {
        let props = RAWRenderer.outputProperties(from: source, keepLocation: keepLocation)
        func sized(_ width: Int, _ height: Int) -> [CFString: Any] {
            var props = props
            if var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                exif[kCGImagePropertyExifPixelXDimension] = width
                exif[kCGImagePropertyExifPixelYDimension] = height
                props[kCGImagePropertyExifDictionary] = exif
            }
            return props
        }
        try? FileManager.default.removeItem(at: out)
        if format == .heic {
            // Short of memory: drawn into memory first in bands (half floats), and everything it
            // was made from let go, so the encode works from the pixels alone.
            let image: CIImage = try autoreleasepool {
                let image = scaled(try make(), longEdge: longEdge)
                return bandCount(for: image.extent.integral) > 1 ? AutoAdjust.Scene.held(image) : image
            }
            do {
                try context.writeHEIF10Representation(
                    of: image.settingProperties(sized(Int(image.extent.width), Int(image.extent.height))), to: out,
                    colorSpace: displayP3,
                    options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality])
            } catch {
                throw RenderError.cannotWrite("\(out.lastPathComponent): \(error.localizedDescription)")
            }
        } else {
            let cg: CGImage = try autoreleasepool {
                let image = scaled(try make(), longEdge: longEdge)
                guard let cg = cgImage(image, rect: image.extent) else { throw RenderError.cannotWrite(out.lastPathComponent) }
                return cg
            }
            try RAWRenderer.writeJPEG(cg, properties: sized(cg.width, cg.height), to: out, quality: quality)
        }
    }

    /// `image` moved to the origin and, if `longEdge` is smaller than its long side, scaled
    /// down to it (whole pixels).
    static func scaled(_ image: CIImage, longEdge: Int?) -> CIImage {
        let e = image.extent
        let placed = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        let long = max(e.width, e.height)
        guard let longEdge, longEdge > 0, CGFloat(longEdge) < long else { return placed }
        let scale = CGFloat(longEdge) / long
        let filter = CIFilter(name: "CILanczosScaleTransform")!
        // Clamped, so the edges don't fade in from transparent.
        filter.setValue(placed.clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(scale, forKey: kCIInputScaleKey)
        filter.setValue(1.0, forKey: kCIInputAspectRatioKey)
        let out = filter.outputImage ?? placed.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let size = CGSize(width: (e.width * scale).rounded(), height: (e.height * scale).rounded())
        return out.cropped(to: CGRect(origin: .zero, size: size))
    }

}
