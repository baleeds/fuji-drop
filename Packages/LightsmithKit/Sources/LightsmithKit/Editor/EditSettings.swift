import CoreGraphics
import Foundation

/// One photo's edit: what the editor's sliders say, stored in the library's variant files so it
/// can be reopened and changed. Every value's default is "no change".
///
/// Versioned: a later app that changes what a value means bumps `currentVersion`; older
/// versions decode with missing keys at their defaults and render as they did.
///
/// - 1: Highlights and Shadows bend the global tone curve.
/// - 2: Highlights and Shadows act locally (dark and bright regions each adjusted, local
///   contrast kept), with a little global curve; adds Smart Contrast and Dehaze.
/// - 3: scene masks (Sky, Greenery, Water) on one branch, noise reduction and burst stacks on
///   another; each app drops the other's fields, so neither should open the other's edits.
/// - 4: both together. Bumped so either version-3 app leaves these edits alone. (Some early
///   version-4 edits carry a `stack` key from editor burst stacking, since removed: ignored.)
/// - 5: a mask's Contrast, raised, is Smart Contrast on the region's own tones (was an S-curve
///   around its mid-tone, which lowering it still is).
/// - 6: on one branch Face Enhance (`faceSkin`, `faceEyes`, `faceMouth`; early edits have one
///   `faceEnhance` amount, read into all three); on another film looks (`look`, `lookAmount`, or
///   an imported `customLook`), grain (`grain`, `grainSize`), `halation` and `vignette`. Each
///   app drops the other's fields.
/// - 7: both together.
/// - 8: an imported look is stored in `look` too (an object, not a name). Bumped so version-7
///   apps, which read `look` as a name only, leave these edits alone; earlier edits render the
///   same and open as version 8.
/// - 9: the film engine (`docs/FILM-PLAN.md`): every edit renders through a film stock
///   (`stock`), and the Light sliders change the light reaching it. One pipeline: an edit
///   from version 8 or before opens as version 9 on Standard, keeping its crop, straighten,
///   white balance, noise, colour, effects, dehaze, masks and an imported table (as a custom
///   stock); its Highlights, Shadows, Whites, Blacks, Smart Contrast and built-in look are
///   dropped, and its base exposure is set again (`needsBaseExposure`). The saved edit
///   is untouched until it changes. (Some version-9 edits from the film engine's
///   developer days carry a `classicVersion`: ignored.)
/// - 10: more masks (`mountains`, `buildings`, `ground`, `subject`, `background`), Dehaze and
///   Clarity inside a mask, and Face Enhance's teeth and lips apart (`faceTeeth`, `faceLips`;
///   an edit's `faceMouth` is read into both). Bumped so version-9 apps, which would drop
///   these, leave the edits alone; version-9 edits open as they are.
/// - 11: the scene model's new masks (`flowers`, `walls`, `windows`, `vehicles`, `animals`).
///   Bumped so version-10 apps leave these edits alone; earlier edits open as they are. (With
///   the new model, Greenery no longer takes in flowers, nor Buildings walls.)
/// - 12: Shadows · Local and Highlights · Local follow their sliders' strength
///   (`FilmTuning.shadowsLocal(for:)`) unless the edit stores them; the editor no longer shows
///   them. Edits from 11 and earlier keep their stored shares (the defaults when absent), so
///   they render as they did. Bumped so version-11 apps, which would render a missing share
///   at the fixed default, leave these edits alone.
/// - 13: detail (`docs/NOISE-PLAN.md`): Texture, Clarity and Sharpening on the whole frame
///   (`texture`, `clarity`, `sharpening`) and in each mask, Clarity edge-aware
///   (`EditDetail.swift`); Face Enhance's hair (`faceHair`). Edits from 12 and earlier keep the plain unsharp-mask Clarity
///   (`unsharpClarity`), so they render as they did. Bumped so version-12 apps, which would drop
///   Texture and Sharpening, leave these edits alone.
/// - 14: quarter turns and a mirror after the crop (`rotation`, `mirrored`). Only edits that
///   use them are saved as 14 (`encoded`), so version-13 apps, which would drop them, leave
///   those alone and still open the rest; earlier edits open as they are.
/// - 15: the Color tool's mixer and wheels (`mixer`, `grading`; `ColorTools.swift`). Only edits
///   that use them are saved as 15, so older apps, which would drop them, leave those alone.
/// - 16: Highlights inside a mask (`MaskAdjustments.highlights`; the Skin mask's is
///   `skinHighlights`); Windows' and Sky's Exposure down to −4, and their tone blended in stops
///   (`blendsInStops`). Edits from 15 and earlier keep blending in light (`linearMaskBlend`), so
///   they render as they did. Only edits that use a mask's Highlights, or Windows' or Sky's tone
///   blended in stops, are saved as 16.
/// - 17: mask layers (`layers`, `Mask`; docs/MASKS-PLAN.md M3): each mask an item on one of
///   the photo's auto masks, invertible and named, in the order they render. An edit from 16 or
///   earlier opens with one layer per region it adjusts (`migratedLayers`); its masked areas may
///   shift once, as masks now come from the reference decode. Only edits with layers are saved as
///   17, so older apps, which would drop them, leave those alone.
/// - 18: a layer's steps on its mask (`Mask.steps`: Choke, Feather; docs/MASKS-PLAN.md M4b).
///   Only edits that use them are saved as 18, so older apps, which would drop them, leave those
///   alone.
/// - 19: Highlights on the Background mask (`MaskRegion.background`'s sliders): a sunlit
///   background behind people in shade. Only edits that use them are saved as 19, so older apps,
///   which would drop them, leave those alone.
/// - 20: masks of several selections (`Mask.selections`; docs/MASKS-PLAN.md M5): the first
///   stored as before, the rest added, subtracted or intersected; and gradients, brushes and smart
///   selections (`MaskSelection.gradient`, `.brush`, `.selected`). Only edits with such a mask are
///   saved as 20, so older apps, which would render only the first or can't read one made by hand,
///   leave those alone.
/// - 21: Vertical and Horizontal (`vertical`, `horizontal`, `focal35`; `Upright`): the picture
///   as the camera would have taken it turned level and square on. Only edits that use them are
///   saved as 21, so older apps, which would drop them, leave those alone.
/// - 22: removals (`removals`, `Removal`; docs/REMOVE-PLAN.md): things taken out of the photo,
///   filled in the decoded light. Only edits with removals are saved as 22, so older apps, which
///   would drop them, leave those alone.
/// - 23: Lens Blur (`lensBlur` in the Detail tool, each mask's `MaskAdjustments.lensBlur` added
///   where it is; docs/BOKEH-PLAN.md): the bokeh already there smoothed as a faster lens would
///   have left it, on the decoded light. Only edits that use it are saved as 23, so older apps,
///   which would drop it, leave those alone.
/// - 24: Highlights on drawn masks (gradients, the brush, smart selections; `MaskRegion.sliders`,
///   `FilmTuning.drawnHighlights`). Only edits that use them are saved as 24, so older apps, which
///   would drop them, leave those alone.
/// - 25: the Color tool's mixer and wheels in a mask (`MaskAdjustments.colorMixer`,
///   `colorGrading`), every region but the Person. Only edits that use them are saved as 25, so
///   older apps, which would drop them, leave those alone. From Dec 17, 2026 a mask's mixer is no
///   longer read (docs/PORTRAIT-PLAN.md): an edit with one opens without it, and saves without it
///   when it next changes.
/// - 26: Skin's Uniformity (`MaskAdjustments.uniformity`, `EditRenderer.evenSkin`): the skin's
///   colour pulled toward its own average round it. Only edits that use it are saved as 26, so
///   older apps, which would drop it, leave those alone.
/// - 27: briefly (Dec 14, 2026 builds) an edit that chose Apple's decoder over LibRaw's
///   (`rawDecoder`). The choice was removed: every X-Trans RAF decodes with LibRaw
///   (docs/LIBRAW-PLAN.md). Such an edit opens as any other, its `rawDecoder` ignored; nothing
///   is saved as 27.
/// - 28: Soften (`soften`, `ColorSoften`): the most saturated colours eased in before the stock.
///   New edits start at `defaultSoften`; earlier edits open at none, so render as they did. Only
///   edits that use it are saved as 28, so older apps, which would drop it, leave those alone.
/// - 29: the sharpener's Radius, Threshold and Halo Suppression (`Noise.radius`, `threshold`,
///   `halo`), for our own sharpening on a RAF on LibRaw. Only edits that move one off its default
///   are saved as 29, so older apps, which would drop them, leave those alone.
/// - 30: the colour editor (`studio`, `ColorStudio`): ranges, curves, the warp mesh, Density and
///   the Offset wheel, after the Color tool's mixer; and refined stocks (`stock` naming a
///   `StockVersion`, "refined:<id>"; docs/STOCK-REFINERY-PLAN.md), the stock's own colour
///   settings applied before the photo's in the same pass. Only edits that use either are saved
///   as 30, so older apps, which would drop the editor or not know the stock, leave those alone.
///   From Dec 15, 2026 the whole frame's colour mixer (`mixer`, from 15) is no longer read: an
///   edit with one opens without it, and saves without it when it next changes. Masks keep
///   theirs. A photo's `studio` keeps only ranges, Density and Offset; curves and the warp mesh
///   (prototype edits) are dropped the same way, and belong to refined stocks.
/// - 31: Face Enhance's Brow Shadow and Under Eyes (`faceBrowShadow`, `faceUnderEyes`;
///   `EyeShadows`, docs/EYE-SHADOWS-PLAN.md): the skin round the eyes evened toward the skin round
///   it. Only edits that use them are saved as 31, so older apps, which would drop them, leave
///   those alone.
/// - 32: the Portrait plan's format (docs/PORTRAIT-PLAN.md, milestone 1): Shadows in a mask
///   (`MaskAdjustments.shadows`), Highlights on every region (Temperature and Tint were already read
///   and rendered on any), the colour
///   editor's ranges and Offset in a mask (`MaskAdjustments.colorStudio`), and Face Enhance's Eyes
///   and Hair each in two (`faceEyeWhites` and `faceIris`, `faceHairDefinition` and
///   `faceHairColor`; an earlier edit's one value is read into both). A mask's Warmth and Hue
///   (Skin's too) are no longer read: an edit with them opens without them, and saves without them
///   when it next changes. Only edits that use something new are saved as 32 (`usesPortraitFormat`),
///   so older apps, which would drop it, leave those alone; each pair's first half keeps its old
///   key, which older apps read as both.
/// - 33: Face Enhance's Blemishes (`faceBlemishes`; `Blemishes`): small red patches on the skin
///   healed from the skin round them. Smooth Skin (`faceSkin`, same key) became redness evening
///   that leaves the face's light alone (docs/PORTRAIT-PLAN.md); earlier edits render with it at
///   their saved amount. Only edits that use Blemishes are saved as 33, so older apps, which would
///   drop it, leave those alone.
/// - 34: each person's own Portrait values (`portraitPeople`, docs/PER-PERSON-PLAN.md): the
///   sliders moved for one person, found by their face (`FaceKey`). Only edits that have them are
///   saved as 34, so older apps, which would drop them, leave those alone.
/// - 35: a mask made by hand (a gradient, brush or smart selection in it) has its tone blended in
///   stops, as Sky's (`blendsInStops`): its soft edge fades the change evenly, where blended in
///   light a darkening showed only near the full end. Edits from 34 and earlier keep blending in
///   light (`drawnLightBlend`), so they render as they did. Only edits with such a mask's tone
///   blended in stops are saved as 35.
/// - 36: Vignetting and Distortion (`lensShading`, `lensDistortion`, the Detail tool's;
///   `LensShading`, `LensDistortion`): the lens's shading taken out before anything else, and its
///   distortion first in the frame's geometry, by its Lensfun profiles (the distortion's kept with
///   the edit, `distortionProfile`). New edits start at all of both; earlier edits open at none,
///   so render as they did. Only edits that use either are saved as 36, so older apps, which
///   would drop them, leave those alone.
/// - 37: Shadows' and Highlights' regional share on the frame's areas (`areaTone`, `AreaTone`),
///   with its own slider each (Area: `shadowsLocal`, `highlightsLocal`). New edits; earlier
///   edits keep the neighbourhood. Only edits that use it are saved as 37.
public struct EditSettings: Codable, Equatable, Sendable {
    public static let currentVersion = 37
    /// The first version with Shadows and Highlights on the areas; edits without it save as an earlier one.
    static let areaToneVersion = 37
    /// The first version with Vignetting and Distortion; edits without them save as an earlier one.
    static let lensShadingVersion = 36
    /// The first version with hand-made masks' tone blended in stops; edits without them save as an earlier one.
    static let drawnStopsVersion = 35
    /// The first version with each person's own Portrait values; edits without them save as an earlier one.
    static let portraitPeopleVersion = 34
    /// The first version with Blemishes; edits without it save as an earlier one.
    static let blemishesVersion = 33
    /// The first version of the Portrait plan's format; edits without it save as an earlier one.
    static let portraitVersion = 32
    /// The first version with Brow Shadow and Under Eyes; edits without them save as an earlier one.
    static let eyeShadowsVersion = 31
    /// The first version with the colour editor; edits without it save as an earlier one.
    static let studioVersion = 30
    /// The first version with the sharpener's Radius, Threshold and Halo; edits without them save as an earlier one.
    static let sharpenerVersion = 29
    /// The first version with Soften; edits without it save as an earlier one.
    static let softenVersion = 28
    /// The first version with Skin's Uniformity; edits without it save as an earlier one.
    static let skinUniformityVersion = 26
    /// The first version with the mixer and wheels in a mask; edits without them save as an earlier one.
    static let maskColorToolsVersion = 25
    /// The first version with Highlights on drawn masks; edits without them save as an earlier one.
    static let drawnHighlightsVersion = 24
    /// The first version with Lens Blur; edits without it save as an earlier one.
    static let lensBlurVersion = 23
    /// The first version with removals; edits without them save as an earlier one.
    static let removalsVersion = 22
    /// The first version with masks of several selections; edits without them save as an earlier one.
    static let maskSelectionsVersion = 20
    /// The first version with Vertical and Horizontal; edits without them save as an earlier one.
    static let uprightVersion = 21
    /// The first version with Highlights on the Background mask; edits without them save as an earlier one.
    static let backgroundHighlightsVersion = 19
    /// The first version with steps on a layer's mask; edits without them save as an earlier one.
    static let maskStepsVersion = 18
    /// The first version with mask layers; edits without them save as an earlier one.
    static let layersVersion = 17
    /// The first version with Highlights inside a mask; edits without them save as an earlier one.
    static let maskHighlightsVersion = 16
    /// The first version with the colour mixer and wheels; edits without them save as an earlier one.
    static let colorToolsVersion = 15
    /// The first version with quarter turns and a mirror; edits without them save as the one before.
    static let orientationVersion = 14
    /// The first version whose Local shares follow the sliders when not stored.
    static let localFollowsVersion = 12
    /// The first version whose masks' Clarity is edge-aware (`EditDetail.swift`).
    static let edgeAwareClarityVersion = 13
    /// The first version of the film engine: earlier edits open on Standard (`decode`).
    static let filmVersion = 9

    /// Adjustments inside one mask region (`MaskRegion`). Exposure in stops (−2…2; Windows and
    /// Sky −4…2, `MaskRegion.exposureRange`), the rest −1…1. A region shows only the sliders that
    /// suit it (`MaskRegion.sliders`); every one renders on any region. (Warmth and Hue, before
    /// version 32, are no longer read: Temperature and Tint, and the ranges, do their jobs.)
    public struct MaskAdjustments: Codable, Equatable, Sendable {
        public var exposure: Double = 0
        /// The region's bright end pulled down (negative) or lifted, keeping its texture
        /// (`FilmLight.maskedTone`): glare on skin, the view through a window.
        public var highlights: Double = 0
        /// The region's dark end lifted (positive) or deepened, keeping its texture: a toe, as
        /// Highlights is a shoulder (`FilmLight.maskedTone`, `FilmTuning.maskShadows`).
        public var shadows: Double = 0
        public var contrast: Double = 0
        /// Removes haze (positive) or adds it, as the Light tool's Dehaze.
        public var dehaze: Double = 0
        /// Local contrast: brings out structure (positive) or softens it.
        public var clarity: Double = 0
        /// Fine detail (leaves, fabric, bark): brought out (positive) or softened (`EditDetail.swift`).
        public var texture: Double = 0
        /// Edges at about a pixel, on top of Apple's sharpening: crisper (positive) or softer.
        public var sharpening: Double = 0
        public var saturation: Double = 0
        /// The region's own white balance, from the edit's, on the editors' white balance scale
        /// (−1…1, `Source.temperatureSliderMireds`, `tintSliderUnits`): Temperature ±150 mireds, positive balancing it for bluer light than the rest
        /// (daylight through a window in a lamp-lit room) so it renders warmer; Tint ±100. On
        /// the light before the stock, as the edit's white balance is (`EditRenderer.lightBalance`).
        public var temperature: Double = 0
        public var tint: Double = 0
        /// Lens Blur, −1…1 (`LensBlur`): added to the Detail tool's where the mask is (more behind
        /// the subject, none on a lamppost; the sum clamped to 0…1). Not applied with the layer's
        /// other sliders: it's gathered with the whole frame's into one blur on the decoded light,
        /// first of all.
        public var lensBlur: Double = 0
        /// Skin's Uniformity, 0…1 (`EditRenderer.evenSkin`): its colour (hue and saturation, not
        /// its light) pulled toward the skin's own average round it, so red hands, a sunburnt neck
        /// or a pale face come nearer the rest. Before its Saturation and colour tools.
        public var uniformity: Double = 0
        /// The region's own wheels (`ColorTools.swift`), on the finished picture inside it, before
        /// the whole frame's. Nil when unused, so only edits that use them save them: set through
        /// `colorGrading`. Every region but the Person (People's colour is its Skin's). (Its old
        /// colour mixer, from version 25, is no longer read: an edit with one opens without it, and
        /// saves without it when it next changes; the ranges do its job.)
        public private(set) var grading: ColorGrading?
        public var colorGrading: ColorGrading {
            get { grading ?? ColorGrading() }
            set { grading = newValue.isIdentity ? nil : newValue }
        }
        /// The colour editor's ranges and Offset inside the region (`ColorStudio`, `forMask`),
        /// after its wheels. Nil when unused: set through `colorStudio`.
        public private(set) var studio: ColorStudio?
        public var colorStudio: ColorStudio {
            get { studio ?? ColorStudio() }
            set {
                let mask = newValue.forMask
                studio = mask.isIdentity ? nil : mask
            }
        }

        public init(exposure: Double = 0, highlights: Double = 0, shadows: Double = 0, contrast: Double = 0, dehaze: Double = 0,
                    clarity: Double = 0, texture: Double = 0, sharpening: Double = 0,
                    temperature: Double = 0, tint: Double = 0, saturation: Double = 0) {
            (self.exposure, self.highlights, self.shadows, self.contrast, self.dehaze) = (exposure, highlights, shadows, contrast, dehaze)
            (self.clarity, self.texture, self.sharpening) = (clarity, texture, sharpening)
            (self.temperature, self.tint, self.saturation) = (temperature, tint, saturation)
        }

        public var isIdentity: Bool { !usesTone && !usesDehaze && !usesDetail && !usesColour && !usesBalance && !usesLensBlur && !usesColorTools && !usesUniformity }
        /// The wheels or colour editor change the picture (Balance alone doesn't).
        var usesColorTools: Bool { !(grading?.isNeutral ?? true) || usesStudio }
        /// The colour editor's ranges or Offset (version 32).
        var usesStudio: Bool { !(studio?.isNeutral ?? true) }
        public var usesLensBlur: Bool { abs(lensBlur) > 0.001 }
        var usesUniformity: Bool { uniformity > 0.001 }
        var usesBalance: Bool { abs(temperature) > 0.001 || abs(tint) > 0.001 }
        /// Exposure, Contrast, Highlights or Shadows: on the light before the stock.
        var usesTone: Bool { abs(exposure) > 0.001 || abs(contrast) > 0.001 || usesHighlights || usesShadows }
        var usesHighlights: Bool { abs(highlights) > 0.001 }
        var usesShadows: Bool { abs(shadows) > 0.001 }
        /// Highlights or Shadows: they measure each pixel's region from the analysis's base layer.
        var readsBase: Bool { usesHighlights || usesShadows }
        var usesDehaze: Bool { abs(dehaze) > 0.001 }
        /// Clarity, Texture or Sharpening.
        var usesDetail: Bool { usesClarity || usesTexture || usesSharpening }
        /// Saturation, on the stock's picture.
        var usesColour: Bool { abs(saturation) > 0.001 }

        private enum CodingKeys: String, CodingKey {
            case exposure, highlights, shadows, contrast, dehaze, clarity, texture, sharpening, saturation, temperature, tint
            case lensBlur, uniformity
            case grading, studio
        }


        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? 0
            highlights = try c.decodeIfPresent(Double.self, forKey: .highlights) ?? 0
            shadows = try c.decodeIfPresent(Double.self, forKey: .shadows) ?? 0
            contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? 0
            dehaze = try c.decodeIfPresent(Double.self, forKey: .dehaze) ?? 0
            clarity = try c.decodeIfPresent(Double.self, forKey: .clarity) ?? 0
            texture = try c.decodeIfPresent(Double.self, forKey: .texture) ?? 0
            sharpening = try c.decodeIfPresent(Double.self, forKey: .sharpening) ?? 0
            // Warmth and Hue (version 31 and earlier) aren't read: dropped.
            saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 0
            temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? 0
            tint = try c.decodeIfPresent(Double.self, forKey: .tint) ?? 0
            lensBlur = try c.decodeIfPresent(Double.self, forKey: .lensBlur) ?? 0
            uniformity = try c.decodeIfPresent(Double.self, forKey: .uniformity) ?? 0
            // The old mixer (`mixer`, versions 25 to 32) isn't read: dropped.
            grading = try c.decodeIfPresent(ColorGrading.self, forKey: .grading)
            // Read part by part (`ColorStudio.init(from:)`): what can't be read never stops the edit opening.
            colorStudio = (try? c.decodeIfPresent(ColorStudio.self, forKey: .studio)) ?? ColorStudio()
        }
    }

    /// Noise reduction and capture sharpening for a RAF, each 0…1: Apple's (`CIRAWFilter`), or
    /// on a LibRaw-backed RAF our own (`LibRawBacking.detail`), which also reads the sharpener's
    /// radius, threshold and halo suppression (Capture One's controls; Apple's sharpening has
    /// none). Those three default to Capture One's defaults, also in edits made before them.
    public struct Noise: Codable, Equatable, Sendable {
        public var luminance: Double
        public var color: Double
        public var sharpness: Double
        /// The sharpener's radius, pixels at full size.
        public var radius: Double
        /// Edges fainter than this (8-bit levels) aren't sharpened: noise stays put.
        public var threshold: Double
        /// 0…1: how far overshoot past an edge's own light and dark is held back.
        public var halo: Double

        public static let defaultRadius = 0.8, defaultThreshold = 1.0, defaultHalo = 0.0

        /// Whether Radius, Threshold or Halo Suppression is off its default (version 29).
        var usesSharpenerControls: Bool {
            abs(radius - Self.defaultRadius) > 0.001 || abs(threshold - Self.defaultThreshold) > 0.001 || abs(halo - Self.defaultHalo) > 0.001
        }

        public init(luminance: Double, color: Double, sharpness: Double, radius: Double = Noise.defaultRadius,
                    threshold: Double = Noise.defaultThreshold, halo: Double = Noise.defaultHalo) {
            self.luminance = luminance
            self.color = color
            self.sharpness = sharpness
            self.radius = radius
            self.threshold = threshold
            self.halo = halo
        }

        private enum CodingKeys: String, CodingKey { case luminance, color, sharpness, radius, threshold, halo }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            luminance = try c.decode(Double.self, forKey: .luminance)
            color = try c.decode(Double.self, forKey: .color)
            sharpness = try c.decode(Double.self, forKey: .sharpness)
            radius = try c.decodeIfPresent(Double.self, forKey: .radius) ?? Self.defaultRadius
            threshold = try c.decodeIfPresent(Double.self, forKey: .threshold) ?? Self.defaultThreshold
            halo = try c.decodeIfPresent(Double.self, forKey: .halo) ?? Self.defaultHalo
        }
    }

    /// Normalized crop rectangle in the straightened image, origin top-left, 0…1.
    public struct Crop: Codable, Equatable, Sendable {
        public var x: Double, y: Double, width: Double, height: Double

        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }

        public static let full = Crop(x: 0, y: 0, width: 1, height: 1)

        /// Kept inside the image and at least 5 % on each side.
        public var clamped: Crop {
            let w = min(max(width, 0.05), 1), h = min(max(height, 0.05), 1)
            return Crop(x: min(max(x, 0), 1 - w), y: min(max(y, 0), 1 - h), width: w, height: h)
        }

        public var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

        public var isFull: Bool { x <= 0.0001 && y <= 0.0001 && width >= 0.9999 && height >= 0.9999 }
    }

    public var version = EditSettings.currentVersion

    /// Stops over the linear decode where the edit starts: Standard's exposure constant plus the
    /// frame's DR stops (`EditRenderer.Source.filmBaseExposure`), set when it's first opened.
    /// Stored so the edit renders the same later whatever the constant becomes.
    public var baseExposure: Double = 0
    /// Stops on top of `baseExposure`: the Exposure slider.
    public var exposure: Double = 0
    /// White balance in kelvin and tint, as Core Image's RAW filter takes them. Nil = as shot.
    public var temperature: Double?
    public var tint: Double?

    /// Tone, −1…1 each.
    public var highlights: Double = 0
    public var shadows: Double = 0
    public var whites: Double = 0
    public var blacks: Double = 0
    /// How much of Shadows and Highlights acts by region rather than by each pixel's tone, 0…1
    /// (`FilmLight`): nil (new edits) follows the slider's strength; stored by edits from
    /// version 11 and earlier. And Contrast, −1…1, steepening or flattening the stock's curve.
    public var shadowsLocal: Double?
    public var highlightsLocal: Double?
    public var effectiveShadowsLocal: Double { shadowsLocal ?? FilmTuning.shadowsLocal(for: shadows) }
    public var effectiveHighlightsLocal: Double { highlightsLocal ?? FilmTuning.highlightsLocal(for: highlights) }
    public var contrast: Double = 0
    /// The masks' Clarity as a plain unsharp mask (`EditRenderer.clarity`), as edits from version
    /// 12 and earlier made it; new edits' is edge-aware (`EditDetail.swift`).
    public var unsharpClarity = false
    /// Windows' and Sky's tone blended in light, as edits from version 15 and earlier made it;
    /// new edits' in stops (`blendsInStops`).
    public var linearMaskBlend = false
    /// Hand-made masks' tone (a gradient, brush or smart selection in the mask) blended in light,
    /// as edits from version 34 and earlier made it; new edits' in stops (`blendsInStops`).
    public var drawnLightBlend = false

    /// Colour, −1…1 each.
    public var saturation: Double = 0
    public var vibrance: Double = 0
    /// Soften, 0…1 (`ColorSoften`): the most saturated colours eased in before the stock. None in
    /// `EditSettings()` and earlier edits; new edits start at `defaultSoften`.
    public var soften: Double = 0
    /// Where a new edit's Soften starts (`ColorSoften`: 0.78 → 1.5).
    public static let defaultSoften = 0.5
    /// The colour wheels (`ColorTools.swift`). Nil when unused, so they're saved only by edits
    /// that use them: set through `colorGrading`, which keeps nothing for an untouched one. (The
    /// whole frame's colour mixer was dropped for the colour editor's ranges: see version 30.)
    public private(set) var grading: ColorGrading?
    public var colorGrading: ColorGrading {
        get { grading ?? ColorGrading() }
        set { grading = newValue.isIdentity ? nil : newValue }
    }
    /// The wheels change the picture (Balance alone doesn't, so it needn't stop an older app
    /// opening the edit).
    var usesColorTools: Bool { !(grading?.isNeutral ?? true) }
    /// The colour editor (`ColorStudio`). Nil when unused: set through `colorStudio`, which keeps
    /// only what a photo's edit has (`forPhoto`: no curves or warp, the Refinery's).
    public private(set) var studio: ColorStudio?
    public var colorStudio: ColorStudio {
        get { studio ?? ColorStudio() }
        set {
            let photo = newValue.forPhoto
            studio = photo.isIdentity ? nil : photo
        }
    }

    /// The film stock's id (`StockLibrary`), or a refined stock's version ("refined:<id>",
    /// `RefinedStocks`). The decode is linear and the stock does all the tone mapping. An edit
    /// with a built-in stock this app doesn't have comes from a newer app (`decode`); rendered
    /// anyway, it shows Standard. A refined stock's version that hasn't arrived yet renders as
    /// Standard until it does (`refinedStockMissing`).
    public var stock: String = StockLibrary.standardID
    /// The refined stock version `stock` names; nil on a built-in stock.
    public var refinedVersion: String? { RefinedStocks.versionID(inStock: stock) }
    /// On a refined stock whose version isn't on this device yet (it syncs ahead of the edits
    /// that use it, but may not have come): shown as Standard meanwhile.
    public var refinedStockMissing: Bool {
        refinedVersion.map { RefinedStocks.shared.version($0) == nil } ?? false
    }
    /// Intensity: the stock mixed with Standard, 0…1.
    public var stockAmount: Double = 1

    /// A custom stock (`StockChoice.custom`): an imported `.cube` table after Standard, and its
    /// Intensity, 0…1.
    public var look: CustomLookRef?
    public var lookAmount: Double = 1
    /// Film grain (`FilmGrain`): amount and size, 0…1 each.
    public var grain: Double = 0
    public var grainSize: Double = EditSettings.defaultGrainSize
    public static let defaultGrainSize = 0.4
    /// Red glow around highlights (`FilmOptics.halation`), 0…1.
    public var halation: Double = 0
    /// Darker (negative) or lighter corners (`FilmOptics.vignette`), −1…1.
    public var vignette: Double = 0

    /// −1…1: removes haze (positive) or adds it.
    public var dehaze: Double = 0

    /// The Detail tool's, on the whole frame, −1…1 each (`EditDetail.swift`): fine detail,
    /// edge-aware local contrast, and edges at about a pixel on top of the RAW's sharpening.
    public var texture: Double = 0
    public var clarity: Double = 0
    public var sharpening: Double = 0
    /// Lens Blur over the whole frame, 0…1 (`LensBlur`): the bokeh already there smoothed, as a
    /// faster lens would have left it; what's in focus stays as it is. Each mask's adds to it.
    public var lensBlur: Double = 0
    /// Vignetting, 0…1 (`LensShading`): how much of the lens's shading is taken out (the gain to
    /// this power), for a lens with a profile. None in `EditSettings()` and earlier edits; new
    /// edits start at `defaultLensShading`.
    public var lensShading: Double = 0
    /// Where a new edit's Vignetting starts: all of it, as Lightroom and Capture One do.
    public static let defaultLensShading = 1.0
    /// Distortion, 0…1 (`LensDistortion`): how much of the lens's distortion is undone, with the
    /// picture enlarged just enough that no edge is empty. None in `EditSettings()` and earlier
    /// edits; new edits start at `defaultLensDistortion`.
    public var lensDistortion: Double = 0
    /// Shadows' and Highlights' regional share (`shadowsLocal`, `highlightsLocal`) acts on the
    /// frame's areas (`AreaTone`'s grid: dark areas lifted or deepened as wholes, bright areas
    /// raised or brought under white) rather than on each pixel's neighbourhood (the analysis'
    /// base layer, about 2 % of the long edge). New edits; earlier ones keep the neighbourhood.
    public var areaTone = false
    /// Whether Shadows or Highlights act on the areas (`areaTone`) with any strength.
    var usesAreaTone: Bool {
        areaTone && (abs(shadows * effectiveShadowsLocal) > 0.001 || abs(highlights * effectiveHighlightsLocal) > 0.001)
    }
    public static let defaultLensDistortion = 1.0
    /// The photo's lens's distortion as it was first opened (`EditRenderer.Source.distortionProfile`):
    /// kept with the edit, so it renders without the photo (the geometry, exports) and the same
    /// always (a newer database changes nothing). Nil for a lens without a profile.
    public var distortionProfile: LensDistortion.Profile?
    /// The photo's lens's shading as it was first opened (`EditRenderer.Source.shadingProfile`):
    /// kept with the edit, as `distortionProfile`. Nil for a lens without a profile.
    public var shadingProfile: LensShading.Correction?
    /// Whether Vignetting and Distortion do anything: an amount and a profile.
    var usesLensShading: Bool { lensShading > 0.001 && shadingProfile != nil }
    var usesLensDistortion: Bool { lensDistortion > 0.001 && distortionProfile != nil }
    var usesLensProfiles: Bool { usesLensShading || usesLensDistortion }
    /// The three as one set of detail sliders.
    var detail: MaskAdjustments {
        get { MaskAdjustments(clarity: clarity, texture: texture, sharpening: sharpening) }
        set { (texture, clarity, sharpening) = (newValue.texture, newValue.clarity, newValue.sharpening) }
    }
    /// A mask's own detail that goes through the bands: an edit from version 12 or earlier keeps
    /// its masks' Clarity as it made it (the unsharp one, applied by the renderer separately).
    func bandDetail(_ adjustments: MaskAdjustments) -> MaskAdjustments {
        var d = adjustments.detail
        if unsharpClarity { d.clarity = 0 }
        return d
    }

    /// Face Enhance, 0…1 each, from the face parts (`FaceParts`): skin evened out; eyes (whites
    /// cleaner and brighter, irises livelier); teeth whiter; lips livelier.
    public var faceSkin: Double = 0
    /// Blemishes, 0…1: small red patches (spots, pimples) healed from the clean skin round them
    /// (`Blemishes`), apart from Smooth Skin's evening (version 33).
    public var faceBlemishes: Double = 0
    /// Eye Whites: whiter and brighter; Iris: livelier (saturation and a little sharpening).
    /// Eye Whites is stored under Eyes' old key (`faceEyes`), which apps from before version 32
    /// read as both.
    public var faceEyeWhites: Double = 0
    public var faceIris: Double = 0
    /// Both of Eyes' halves at once (Auto, and the editors until they show them apart); read,
    /// the stronger.
    public var faceEyes: Double {
        get { max(faceEyeWhites, faceIris) }
        set { (faceEyeWhites, faceIris) = (newValue, newValue) }
    }
    public var faceTeeth: Double = 0
    public var faceLips: Double = 0
    /// Hair's Definition: its strands brought out (Texture, a little Sharpening and Clarity in the
    /// hair mask), 0…1; its Color: richer (saturation in it). Definition is stored under Hair's old
    /// key (`faceHair`), as Eye Whites is.
    public var faceHairDefinition: Double = 0
    public var faceHairColor: Double = 0
    /// Both of Hair's halves at once, as `faceEyes`.
    public var faceHair: Double {
        get { max(faceHairDefinition, faceHairColor) }
        set { (faceHairDefinition, faceHairColor) = (newValue, newValue) }
    }
    /// Eyes' or Hair's halves apart (version 32).
    var usesFacePairs: Bool { faceEyeWhites != faceIris || faceHairDefinition != faceHairColor }
    /// The skin round the eyes evened toward the skin round it (`EyeShadows`), 0…1 each: above
    /// the eye line (light only: raccoon eyes, a deep socket), and below it (light and colour:
    /// dark under-eyes). Each lifts only what's darker than a face is in good light.
    public var faceBrowShadow: Double = 0
    public var faceUnderEyes: Double = 0
    /// Each person's own Portrait values (`PortraitPerson`; version 34); everyone else, and every
    /// slider a person hasn't moved, follows All. Saved only when there are some.
    public var portraitPeople: [PortraitPerson] {
        get { people ?? [] }
        set { people = newValue.isEmpty ? nil : newValue }
    }
    private var people: [PortraitPerson]?
    var usesEyeShadows: Bool { faceBrowShadow > 0.001 || faceUnderEyes > 0.001 }
    public var usesFaces: Bool {
        faceSkin > 0.001 || faceBlemishes > 0.001 || faceEyes > 0.001 || faceTeeth > 0.001 || faceLips > 0.001 || faceHair > 0.001 || usesEyeShadows
            || overrides { $0.face != nil }
    }
    /// Every Face Enhance amount off.
    public mutating func clearFaceEnhance() {
        (faceSkin, faceEyes, faceTeeth, faceLips, faceHair) = (0, 0, 0, 0, 0)
        (faceBrowShadow, faceUnderEyes, faceBlemishes) = (0, 0, 0)
    }
    /// Whether rendering needs the masks measured, and with face parts (Face Enhance, and Skin,
    /// which is exact on faces): the editor and the save ask the same. The Subject's and the
    /// Background's detail stop at skin, so they need it exact too: without the face parts skin
    /// is the colour rule, which takes in pale clothes, and the save would differ from the preview.
    /// Gradients, brushes and smart selections alone need nothing measured (docs/MASKS-PLAN.md M5
    /// steps 2–4): they're made by hand (a brush's or smart selection's pixels come with the edit,
    /// `drawnFiles`). Their detail stops at skin too
    /// (`needsFaceParts`), so one with detail needs them.
    public var needsMasks: Bool { usesMeasuredMasks || needsFaceParts }
    /// Skin is exact on faces with the face parts; a mask's detail stops at skin, so a layer that
    /// takes in people (the Subject, an inverted mask) needs them too: without, skin is the colour
    /// rule, which takes in pale clothes, and the save would differ from the preview.
    public var needsFaceParts: Bool {
        // Anyone's own values: they're found by their face, in their share of the people.
        usesFaces || portraitPeople.contains { !$0.values.isEmpty } || activeLayers.contains { layer in
            let detail = bandDetail(layer.adjustments).usesDetail
            return layer.selections.contains {
                $0.kind == .skin || (detail && ($0.kind == .subject || $0.autoMask == nil || $0.inverted))
            }
        }
    }

    /// The masks (docs/MASKS-PLAN.md M3), in the order they render. People is a person layer
    /// with its skin layer straight after (`addLayer`); scene masks leave the people out.
    public var layers: [Mask] = []
    /// The stored edit had layers this app can't read (a newer app's mask kind), left out of
    /// `layers`: it opens read-only (`isFromNewerApp`), so they aren't lost. Not stored.
    public private(set) var hasUnreadableLayers = false

    /// The adjustments of the first layer taking the region's behaviour (`layerIndex`; none: no
    /// change). Set: that layer's, or a new layer on the region (`addLayer`) when there is none
    /// and the value changes something. A layer set back to no change stays (it may be one the
    /// user named or moved); with no adjustments it renders nothing. For Auto and code that
    /// thinks in regions; the editors edit `layers`.
    public subscript(region: MaskRegion) -> MaskAdjustments {
        get { layerIndex(region).map { layers[$0].adjustments } ?? MaskAdjustments() }
        set {
            let newValue = region.keeping(newValue)
            if let i = layerIndex(region) {
                layers[i].adjustments = newValue
            } else if !newValue.isIdentity {
                addLayer(region)
                if let i = layerIndex(region) { layers[i].adjustments = newValue }
            }
        }
    }

    /// The regions of the layers with adjustments, in render order.
    public var masksInUse: [MaskRegion] { activeLayers.map(\.region) }
    public var usesMasks: Bool { !activeLayers.isEmpty }
    /// Whether a mask that changes the picture uses one of the photo's measured masks (not only
    /// drawn ones).
    /// Lens Blur needs the Subject too (its depth order, `LensBlur`), mask or not.
    public var usesMeasuredMasks: Bool { activeLayers.contains(where: \.isMeasured) || usesLensBlur }
    /// The brushes' and smart selections' files of every mask (Show Mask shows one without
    /// adjustments): what renders need besides the photo's masks (`DrawnMasks`).
    /// With the removals' areas and holes (`Removal`).
    public var drawnFiles: [MaskFile] {
        layers.flatMap(\.drawnFiles) + removals.flatMap { [$0.area, $0.patch?.hole].compactMap { $0 } }
    }
    /// Those of the masks that change the picture, and the holes of the removals that do: what a
    /// render, a preview or an export can't do without (one kept only for Show Mask doesn't hold
    /// them up).
    public var activeDrawnFiles: [MaskFile] { activeLayers.flatMap(\.drawnFiles) + renderedPatches.map(\.hole) }
    /// The hashes of the files of `drawnFiles` and of the removals' fills that aren't here
    /// (`DrawnMasks`, `RemovalPatches`): what the library's `loadDrawn` puts in.
    public var drawnFilesMissing: [String] {
        drawnFiles.filter { !DrawnMasks.shared.has($0) }.map(\.hash)
            + removals.compactMap(\.patch?.hash).filter { !RemovalPatches.shared.has($0) }
    }
    /// Whether the files a render needs are here: `activeDrawnFiles` and the rendered fills.
    public var activeFilesHere: Bool { DrawnMasks.shared.has(activeDrawnFiles) && patchesHere }
    /// Whether the rendered removals' fills are here (`RemovalPatches`).
    private var patchesHere: Bool { renderedPatches.allSatisfy { RemovalPatches.shared.has($0.hash) } }
    /// Whether the rendered removals' fills and holes are here: what measuring masks with them needs.
    public var removalFilesHere: Bool { DrawnMasks.shared.has(renderedPatches.map(\.hole)) && patchesHere }
    /// The hashes of the rendered removals whose fill and hole are here now: the ones a decode
    /// made now puts in (`RemovalPatches.apply` leaves out the others). A held decode is reused
    /// only while this is what it was made with, so one made before a fill came (fetched from
    /// the store) isn't shown without it once it's here.
    public var placedPatches: [String] {
        renderedPatches.filter { RemovalPatches.shared.has($0.hash) && DrawnMasks.shared.has($0.hole) }.map(\.hash)
    }
    public var usesScene: Bool { activeSelections.contains { $0.kind.sceneGroup != nil } }
    public var usesSubject: Bool { activeSelections.contains { $0.kind == .subject } }
    public var usesPeople: Bool { activeSelections.contains { $0.kind.isPeople } }
    /// Every selection of the layers that change the picture.
    var activeSelections: [MaskSelection] { activeLayers.flatMap(\.selections) }
    /// Whether a mask's tone is blended in stops (version 16; Highlights are only ever).
    var usesVersion16Masks: Bool { activeLayers.contains { blendsInStops($0) && $0.adjustments.usesTone } }
    /// Whether a layer's tone (Exposure, Contrast, Highlights) is blended in stops rather than
    /// in light (`FilmLight.maskedTone`): deep-exposure regions (`MaskRegion.deepExposure`)
    /// unless the edit is from version 15 or earlier; Highlights (new in 16) and Shadows (32) always.
    func blendsInStops(_ layer: Mask) -> Bool {
        layer.adjustments.readsBase || (layer.region.deepExposure && !linearMaskBlend) || (!drawnLightBlend && layer.hasDrawnParts)
    }
    /// Whether a mask uses Highlights or Shadows (`MaskAdjustments.readsBase`), which need the
    /// analysis's base layer.
    public var usesMaskBase: Bool {
        activeLayers.contains { $0.adjustments.readsBase }
            || overrides { $0.layer.map { $0.slider == .highlights || $0.slider == .shadows } ?? false }
    }
    /// The layers whose Lens Blur renders (`LensBlur`): those with it whose region offers it.
    var lensBlurLayers: [Mask] {
        activeLayers.filter { $0.adjustments.usesLensBlur && $0.region.sliders.contains(.lensBlur) }
    }
    /// The most Lens Blur anywhere could be: the whole frame's with every mask's that adds.
    var lensBlurMost: Double {
        min(1, max(lensBlur, 0) + lensBlurLayers.reduce(0) { $0 + max($1.adjustments.lensBlur, 0) })
    }
    public var usesLensBlur: Bool { lensBlurMost > 0.001 }
    /// Whether a mask uses Dehaze (which needs the analysis's haze map).
    public var usesMaskDehaze: Bool { activeLayers.contains { $0.adjustments.usesDehaze } }

    /// Degrees, −45…45; positive turns the picture counter-clockwise.
    public var straighten: Double = 0
    /// Degrees the camera was tipped up from level (−30…30, `Upright`): positive straightens
    /// buildings that lean in towards the top. After `straighten`, so along the straightened
    /// picture's up.
    public var vertical: Double = 0
    /// Degrees the camera was turned right of square on (−30…30, `Upright`): positive brings
    /// the right side forward, so a wall running away to the right faces the lens.
    public var horizontal: Double = 0
    /// The lens's 35 mm-equivalent focal length (`EditRenderer.Source.focal35`), for Vertical and
    /// Horizontal. The photo's, like `baseExposure`: set by `unedited` and `prepareForEditing`,
    /// kept by `cleared`, not part of Geometry (so resetting it, or a later paste from another
    /// photo, keeps this lens). Stored so every render and the crop overlay warp alike. 0 if
    /// unknown (`Upright` takes 35 mm).
    public var focal35: Double = 0
    /// Whether Vertical or Horizontal is set (more than a turn).
    public var usesUpright: Bool { abs(vertical) > 0.001 || abs(horizontal) > 0.001 }
    /// In the straightened picture, before `mirrored` and `rotation` (`shownCrop` is the same
    /// rectangle in the finished picture).
    public var crop: Crop = .full
    /// Quarter turns clockwise, 0…3, after the crop (and after `mirrored`).
    public var rotation: Int = 0 { didSet { rotation = (rotation % 4 + 4) % 4 } }
    /// Flipped left to right after the crop, before `rotation`.
    public var mirrored = false

    /// Straighten as it turns the finished picture (positive anticlockwise): the mirror comes
    /// after the straighten, so mirrored, the stored angle turns it the other way.
    public var shownStraighten: Double {
        get { mirrored ? -straighten : straighten }
        set { straighten = mirrored ? -newValue : newValue }
    }

    /// Vertical and Horizontal as they move the finished picture: Vertical widens its top,
    /// Horizontal enlarges its right side. The warp comes before the mirror and the quarter
    /// turns, so on a sideways picture they swap, and a flip or turn can change their sign.
    /// Each quarter turn clockwise brings the left side to the top (as `orientedPoint`).
    var shownUpright: (vertical: Double, horizontal: Double) {
        get {
            var p = (vertical: vertical, horizontal: mirrored ? -horizontal : horizontal)
            for _ in 0..<rotation { p = (-p.horizontal, p.vertical) }
            return p
        }
        set {
            var p = newValue
            for _ in 0..<rotation { p = (p.horizontal, -p.vertical) }
            (vertical, horizontal) = (p.vertical, mirrored ? -p.horizontal : p.horizontal)
        }
    }
    public var shownVertical: Double {
        get { shownUpright.vertical }
        set { shownUpright.vertical = newValue }
    }
    public var shownHorizontal: Double {
        get { shownUpright.horizontal }
        set { shownUpright.horizontal = newValue }
    }

    /// Whether the finished picture is turned on its side (its width and height swap).
    public var turnsSideways: Bool { rotation % 2 == 1 }

    /// A size in the straightened picture as the finished picture has it.
    public func orientedSize(_ size: CGSize) -> CGSize {
        turnsSideways ? CGSize(width: size.height, height: size.width) : size
    }

    /// The finished picture's size (as `EditRenderer.geometry` makes it) from the decoded one's.
    public func finishedSize(of size: CGSize) -> CGSize {
        let c = crop.clamped
        return orientedSize(CGSize(width: size.width * c.width, height: size.height * c.height))
    }

    /// A normalized point (top-left origin) in the cropped picture, where it lands after
    /// `mirrored` and `rotation`.
    public func orientedPoint(_ p: CGPoint) -> CGPoint {
        var p = mirrored ? CGPoint(x: 1 - p.x, y: p.y) : p
        for _ in 0..<rotation { p = CGPoint(x: 1 - p.y, y: p.x) }
        return p
    }

    /// `orientedPoint` undone: a point in the finished picture, in the cropped one.
    public func unorientedPoint(_ p: CGPoint) -> CGPoint {
        var p = p
        for _ in 0..<rotation { p = CGPoint(x: p.y, y: 1 - p.x) }
        return mirrored ? CGPoint(x: 1 - p.x, y: p.y) : p
    }

    /// The crop as it shows in the finished picture's orientation, for drawing and dragging the
    /// crop frame; set, it's turned back.
    public var shownCrop: Crop {
        get { Self.mapped(crop, orientedPoint) }
        set { crop = Self.mapped(newValue, unorientedPoint) }
    }

    private static func mapped(_ c: Crop, _ f: (CGPoint) -> CGPoint) -> Crop {
        let a = f(CGPoint(x: c.x, y: c.y)), b = f(CGPoint(x: c.x + c.width, y: c.y + c.height))
        return Crop(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    /// Turns the finished picture a quarter turn anticlockwise.
    public mutating func rotateLeft() { rotation = (rotation + 3) % 4 }

    /// Flips the finished picture left to right as it shows (on its side, that's top to
    /// bottom of the cropped picture: a mirror and a half turn).
    public mutating func mirrorShown() {
        mirrored.toggle()
        if turnsSideways { rotation = (rotation + 2) % 4 }
    }

    /// Nil: Apple's defaults (edits from version 1; DNGs, which Core Image renders without
    /// noise reduction or sharpening).
    public var noise: Noise?

    /// Things taken out of the photo (docs/REMOVE-PLAN.md), in the order they were made: each
    /// fill is made on the decode with the ones before it in.
    public var removals: [Removal] = []
    /// The removals that change the picture.
    public var renderedRemovals: [Removal] { removals.filter(\.renders) }
    /// Their fills, in order.
    public var renderedPatches: [RemovalPatch] { removals.filter(\.shown).compactMap(\.patch) }
    /// What the masks measured with the removals in are kept under (`LibraryPhotoItem.removalMeasurements`):
    /// their fills' hashes, in order; nil when none renders (the photo's own masks then).
    public var removalMasksKey: String? {
        let hashes = renderedPatches.map(\.hash)
        return hashes.isEmpty ? nil : hashes.joined(separator: "+")
    }

    public init() {}

    /// A new edit of `source`: the default stock and Intensity (`StockLibrary.defaultID`, Classic
    /// at 70 %) at its starting exposure, with its starting noise reduction. What the editor opens
    /// with and what an unedited save renders (`RAWRenderer`).
    public static func unedited(_ source: EditRenderer.Source) -> EditSettings {
        neutralStart(source).withNewEditDefaults
    }

    /// A new edit of `source` on Neutral at full Intensity: for measurements fitted there.
    static func neutralStart(_ source: EditRenderer.Source) -> EditSettings {
        var s = EditSettings()
        s.baseExposure = source.filmBaseExposure
        s.noise = source.tunedNoise
        s.focal35 = source.focal35
        (s.distortionProfile, s.shadingProfile) = (source.distortionProfile, source.shadingProfile)
        return s
    }

    /// What Auto, the masks and the analysis measure `source` on: `EditSettings()` with all of the
    /// lens's vignetting corrected when there's a profile of it (`LensShading`), so they judge the
    /// light the picture shows, not corners the correction then brightens (Dec 21). Distortion
    /// isn't in it: it only moves pixels, after the measuring (`EditRenderer.geometry`).
    static func measuring(_ source: EditRenderer.Source) -> EditSettings {
        var s = EditSettings()
        s.shadingProfile = source.shadingProfile
        s.lensShading = source.shadingProfile == nil ? 0 : defaultLensShading
        return s
    }

    /// No edits, on the default stock (as a new edit opens), keeping this edit's base exposure
    /// and lens (Reset).
    public var cleared: EditSettings {
        var s = EditSettings()
        (s.baseExposure, s.focal35, s.distortionProfile, s.shadingProfile) = (baseExposure, focal35, distortionProfile, shadingProfile)
        return s.withNewEditDefaults  // after the profiles: Vignetting and Distortion start by them
    }

    /// These settings with a new edit's defaults: the default stock and Intensity, Soften,
    /// Vignetting and Distortion, and Shadows and Highlights on the areas (`areaTone`).
    /// (`EditSettings()` stays on Standard with no Soften: it is what an edit saved without them
    /// means, and what Auto and the masks measure on.)
    var withNewEditDefaults: EditSettings {
        var s = self
        (s.stock, s.stockAmount) = (StockLibrary.defaultID, StockLibrary.defaultAmount)
        s.soften = Self.defaultSoften
        // Vignetting and Distortion: all of each the photo's lens has a profile of, none otherwise
        // (so an edit doesn't claim to use them and save as 36 for nothing).
        s.lensShading = s.shadingProfile == nil ? 0 : Self.defaultLensShading
        s.lensDistortion = s.distortionProfile == nil ? 0 : Self.defaultLensDistortion
        s.areaTone = true
        return s
    }

    /// What Before (press and hold) shows: no edits (`cleared`) but the crop, straighten,
    /// rotation and mirror, and the lens's Distortion (part of the frame too), so only the look
    /// and light change.
    public var before: EditSettings {
        var s = cleared
        s.copy(.geometry, from: self)
        (s.lensDistortion, s.lensShading) = (lensDistortion, lensShading)
        return s
    }

    /// The values each editor tool sets, for resetting one tool or asking whether it changed
    /// anything. Not the base exposure, nor the stored Local shares and Clarity flag older
    /// edits carry (they follow their sliders, and at zero do nothing).
    public enum Part: CaseIterable, Sendable {
        case stock, light, color, masks, detail, geometry, removals
    }

    /// Sets one part's values to `other`'s (with `other` a start, that part's reset).
    public mutating func copy(_ part: Part, from o: EditSettings) {
        switch part {
        case .stock:
            (stock, stockAmount, look, lookAmount) = (o.stock, o.stockAmount, o.look, o.lookAmount)
            (halation, vignette, grain, grainSize) = (o.halation, o.vignette, o.grain, o.grainSize)
        case .light:
            // White balance with the light: the editors show it at the top of Light.
            (temperature, tint) = (o.temperature, o.tint)
            (exposure, contrast, highlights, shadows) = (o.exposure, o.contrast, o.highlights, o.shadows)
            (whites, blacks, dehaze) = (o.whites, o.blacks, o.dehaze)
            areaTone = o.areaTone
        case .color:
            (vibrance, saturation, soften) = (o.vibrance, o.saturation, o.soften)
            (grading, studio) = (o.grading, o.studio)
        case .masks:
            layers = o.layers
            (faceSkin, faceTeeth, faceLips) = (o.faceSkin, o.faceTeeth, o.faceLips)
            (faceEyeWhites, faceIris, faceHairDefinition, faceHairColor) = (o.faceEyeWhites, o.faceIris, o.faceHairDefinition, o.faceHairColor)
            (faceBrowShadow, faceUnderEyes, faceBlemishes) = (o.faceBrowShadow, o.faceUnderEyes, o.faceBlemishes)
            portraitPeople = o.portraitPeople
        case .detail:
            (texture, clarity, sharpening, noise) = (o.texture, o.clarity, o.sharpening, o.noise)
            (lensBlur, lensShading, lensDistortion) = (o.lensBlur, o.lensShading, o.lensDistortion)
        case .removals:
            removals = o.removals
        case .geometry:
            (crop, straighten, rotation, mirrored) = (o.crop, o.straighten, o.rotation, o.mirrored)
            (vertical, horizontal) = (o.vertical, o.horizontal)
        }
    }

    /// Whether this edit's values for `part` differ from `other`'s.
    public func differs(in part: Part, from other: EditSettings) -> Bool {
        var s = self
        s.copy(part, from: other)
        return s != self
    }

    /// Decoded from a version-8 or earlier edit: its base exposure was matched to the camera's
    /// JPEG through Apple's render; the editor sets it again from the RAW. Never saved.
    public var needsBaseExposure = false

    /// Decoded from an early version-4 edit made on a burst stack's DNG (editor stacking, since
    /// removed): its brightness, white balance and noise were set for that DNG, not the RAF.
    /// Never saved.
    public var madeOnStack = false

    /// Whether the RAW decode (pipeline, exposure, white balance, noise reduction) is
    /// the same: a decode or an analysis made for one can be reused for the other.
    public func sameDecode(as other: EditSettings) -> Bool {
        baseExposure + exposure == other.baseExposure + other.exposure
            && temperature == other.temperature && tint == other.tint
            && noise == other.noise && lensShading == other.lensShading && shadingProfile == other.shadingProfile
            && usesLensProfiles == other.usesLensProfiles
            && renderedPatches == other.renderedPatches
    }

    // MARK: Coding

    private enum CodingKeys: String, CodingKey {
        case version, baseExposure, exposure, temperature, tint, highlights, shadows, whites, blacks
        case shadowsLocal, highlightsLocal, contrast, unsharpClarity, linearMaskBlend, drawnLightBlend
        case saturation, vibrance, soften, look, lookAmount, grain, grainSize, halation, vignette, straighten, crop, dehaze
        case vertical, horizontal, focal35
        case rotation, mirrored
        case layers, removals
        case noise, faceSkin, faceBlemishes, faceTeeth, faceLips, faceBrowShadow, faceUnderEyes
        case faceEyeWhites = "faceEyes", faceIris, faceHairDefinition = "faceHair", faceHairColor
        case texture, clarity, sharpening, lensBlur, lensShading, lensDistortion, distortionProfile, shadingProfile
        case areaTone
        case people = "portraitPeople"
        case stock, stockAmount
        case grading, studio
    }

    private enum RemovedKeys: String, CodingKey {
        case stack, faceEnhance, customLook, faceMouth
        // Version 16 and earlier: each region's adjustments, People's in their own fields.
        case peopleExposure, peopleContrast, skinHighlights, skinSaturation
        case sky, mountains, greenery, water, buildings, ground, subject, background
        case flowers, walls, windows, vehicles, animals
    }

    /// A layer, or nothing for one this app can't read (a newer app's mask kind): the edit still
    /// opens, as a newer app's, read-only (`hasUnreadableLayers`, `isFromNewerApp`).
    private struct DecodedLayer: Decodable {
        let layer: Mask?
        init(from decoder: Decoder) throws { layer = try? Mask(from: decoder) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        baseExposure = try c.decodeIfPresent(Double.self, forKey: .baseExposure) ?? 0
        exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? 0
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature)
        tint = try c.decodeIfPresent(Double.self, forKey: .tint)
        highlights = try c.decodeIfPresent(Double.self, forKey: .highlights) ?? 0
        shadows = try c.decodeIfPresent(Double.self, forKey: .shadows) ?? 0
        whites = try c.decodeIfPresent(Double.self, forKey: .whites) ?? 0
        blacks = try c.decodeIfPresent(Double.self, forKey: .blacks) ?? 0
        // Before version 12 a missing share meant the fixed default; since, the slider's strength.
        let fixed = version < Self.localFollowsVersion
        shadowsLocal = try c.decodeIfPresent(Double.self, forKey: .shadowsLocal) ?? (fixed ? FilmTuning.shadowsLocal : nil)
        highlightsLocal = try c.decodeIfPresent(Double.self, forKey: .highlightsLocal) ?? (fixed ? FilmTuning.highlightsLocal : nil)
        unsharpClarity = try c.decodeIfPresent(Bool.self, forKey: .unsharpClarity) ?? (version < Self.edgeAwareClarityVersion)
        linearMaskBlend = try c.decodeIfPresent(Bool.self, forKey: .linearMaskBlend) ?? (version < Self.maskHighlightsVersion)
        drawnLightBlend = try c.decodeIfPresent(Bool.self, forKey: .drawnLightBlend) ?? (version < Self.drawnStopsVersion)
        contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? 0
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 0
        vibrance = try c.decodeIfPresent(Double.self, forKey: .vibrance) ?? 0
        soften = try c.decodeIfPresent(Double.self, forKey: .soften) ?? 0
        // Before version 9 `look` was also a built-in look's name: dropped.
        look = try? c.decodeIfPresent(CustomLookRef.self, forKey: .look)
        lookAmount = try c.decodeIfPresent(Double.self, forKey: .lookAmount) ?? 1
        grain = try c.decodeIfPresent(Double.self, forKey: .grain) ?? 0
        grainSize = try c.decodeIfPresent(Double.self, forKey: .grainSize) ?? Self.defaultGrainSize
        halation = try c.decodeIfPresent(Double.self, forKey: .halation) ?? 0
        vignette = try c.decodeIfPresent(Double.self, forKey: .vignette) ?? 0
        straighten = try c.decodeIfPresent(Double.self, forKey: .straighten) ?? 0
        vertical = try c.decodeIfPresent(Double.self, forKey: .vertical) ?? 0
        horizontal = try c.decodeIfPresent(Double.self, forKey: .horizontal) ?? 0
        focal35 = try c.decodeIfPresent(Double.self, forKey: .focal35) ?? 0
        crop = try c.decodeIfPresent(Crop.self, forKey: .crop) ?? .full
        rotation = ((try c.decodeIfPresent(Int.self, forKey: .rotation) ?? 0) % 4 + 4) % 4
        mirrored = try c.decodeIfPresent(Bool.self, forKey: .mirrored) ?? false
        dehaze = try c.decodeIfPresent(Double.self, forKey: .dehaze) ?? 0
        let migrated: Bool
        if let decoded = try c.decodeIfPresent([DecodedLayer].self, forKey: .layers) {
            layers = decoded.compactMap(\.layer)
            hasUnreadableLayers = layers.count < decoded.count
            migrated = false
        } else {
            layers = try Self.decodeRegions(decoder)
            migrated = true
        }
        noise = try c.decodeIfPresent(Noise.self, forKey: .noise)
        removals = try c.decodeIfPresent([Removal].self, forKey: .removals) ?? []
        faceSkin = try c.decodeIfPresent(Double.self, forKey: .faceSkin) ?? 0
        faceBlemishes = try c.decodeIfPresent(Double.self, forKey: .faceBlemishes) ?? 0
        faceEyeWhites = try c.decodeIfPresent(Double.self, forKey: .faceEyeWhites) ?? 0
        // Before version 32, one value for both halves.
        faceIris = try c.decodeIfPresent(Double.self, forKey: .faceIris) ?? faceEyeWhites
        faceTeeth = try c.decodeIfPresent(Double.self, forKey: .faceTeeth) ?? 0
        faceLips = try c.decodeIfPresent(Double.self, forKey: .faceLips) ?? 0
        faceHairDefinition = try c.decodeIfPresent(Double.self, forKey: .faceHairDefinition) ?? 0
        faceHairColor = try c.decodeIfPresent(Double.self, forKey: .faceHairColor) ?? faceHairDefinition
        faceBrowShadow = try c.decodeIfPresent(Double.self, forKey: .faceBrowShadow) ?? 0
        faceUnderEyes = try c.decodeIfPresent(Double.self, forKey: .faceUnderEyes) ?? 0
        people = try c.decodeIfPresent([PortraitPerson].self, forKey: .people).flatMap { $0.isEmpty ? nil : $0 }
        texture = try c.decodeIfPresent(Double.self, forKey: .texture) ?? 0
        clarity = try c.decodeIfPresent(Double.self, forKey: .clarity) ?? 0
        sharpening = try c.decodeIfPresent(Double.self, forKey: .sharpening) ?? 0
        lensBlur = try c.decodeIfPresent(Double.self, forKey: .lensBlur) ?? 0
        lensShading = try c.decodeIfPresent(Double.self, forKey: .lensShading) ?? 0
        lensDistortion = try c.decodeIfPresent(Double.self, forKey: .lensDistortion) ?? 0
        areaTone = try c.decodeIfPresent(Bool.self, forKey: .areaTone) ?? false
        distortionProfile = try? c.decodeIfPresent(LensDistortion.Profile.self, forKey: .distortionProfile)
        shadingProfile = try? c.decodeIfPresent(LensShading.Correction.self, forKey: .shadingProfile)
        stock = try c.decodeIfPresent(String.self, forKey: .stock) ?? StockLibrary.standardID
        stockAmount = try c.decodeIfPresent(Double.self, forKey: .stockAmount) ?? 1
        colorGrading = try c.decodeIfPresent(ColorGrading.self, forKey: .grading) ?? ColorGrading()
        // Read part by part (`ColorStudio.init(from:)`): what can't be read never stops the edit opening.
        colorStudio = (try? c.decodeIfPresent(ColorStudio.self, forKey: .studio)) ?? ColorStudio()
        let removed = try decoder.container(keyedBy: RemovedKeys.self)
        // Before version 10 teeth and lips were one amount.
        if let mouth = try removed.decodeIfPresent(Double.self, forKey: .faceMouth) {
            (faceTeeth, faceLips) = (mouth, mouth)
        }
        if !c.contains(.faceSkin), !c.contains(.faceEyeWhites), !removed.contains(.faceMouth),
           let one = try removed.decodeIfPresent(Double.self, forKey: .faceEnhance) {
            (faceSkin, faceEyes, faceTeeth, faceLips) = (one, one, one, one)
        }
        madeOnStack = removed.contains(.stack)
        // Version-6 film edits kept an imported look under its own key.
        if let ref = try removed.decodeIfPresent(CustomLookRef.self, forKey: .customLook) { look = ref }
        // Face Enhance's sliders are People's: an old edit with only Face Enhance gets People.
        if migrated, usesFaces, layerIndex(.person) == nil { addLayer(.person) }
    }

    /// An edit from version 16 or earlier: its regions' adjustments as layers (`migratedLayers`).
    private static func decodeRegions(_ decoder: Decoder) throws -> [Mask] {
        let c = try decoder.container(keyedBy: RemovedKeys.self)
        func value(_ key: RemovedKeys) throws -> Double { try c.decodeIfPresent(Double.self, forKey: key) ?? 0 }
        var regions: [MaskRegion: MaskAdjustments] = [:]
        regions[.person] = MaskAdjustments(exposure: try value(.peopleExposure), contrast: try value(.peopleContrast))
        // Skin's Warmth and Hue are dropped (version 32).
        regions[.skin] = MaskAdjustments(highlights: try value(.skinHighlights), saturation: try value(.skinSaturation))
        for region in MaskRegion.allCases where region != .person && region != .skin {
            if let key = RemovedKeys(stringValue: region.rawValue) {
                regions[region] = try c.decodeIfPresent(MaskAdjustments.self, forKey: key)
            }
        }
        return migratedLayers(regions)
    }

    /// JSON as stored (the library's variant files).
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(forStorage)
    }

    /// This edit labelled with the oldest version that renders it as it is, so older apps open
    /// what they can. Used for the library's variant files.
    var forStorage: EditSettings {
        var s = self
        // The newest feature it uses, else the oldest version this format is still read as.
        let uses = [(Self.areaToneVersion, usesAreaTone), (Self.lensShadingVersion, usesLensProfiles), (Self.drawnStopsVersion, !drawnLightBlend && activeLayers.contains { $0.hasDrawnParts && $0.adjustments.usesTone }), (Self.portraitPeopleVersion, !portraitPeople.isEmpty), (Self.blemishesVersion, faceBlemishes > 0.001), (Self.portraitVersion, usesPortraitFormat), (Self.eyeShadowsVersion, usesEyeShadows), (Self.studioVersion, studio != nil || refinedVersion != nil), (Self.sharpenerVersion, noise?.usesSharpenerControls == true), (Self.softenVersion, soften > 0.001), (Self.skinUniformityVersion, activeLayers.contains { $0.adjustments.usesUniformity }),
                    (Self.maskColorToolsVersion, activeLayers.contains { $0.adjustments.usesColorTools }),
                    (Self.drawnHighlightsVersion, activeLayers.contains { $0.region.isDrawn && $0.adjustments.usesHighlights }),
                    (Self.lensBlurVersion, abs(lensBlur) > 0.001 || activeLayers.contains { $0.adjustments.usesLensBlur }), (Self.removalsVersion, !removals.isEmpty), (Self.uprightVersion, usesUpright), (Self.maskSelectionsVersion, layers.contains { $0.isCombined || $0.isDrawn }),
                    (Self.backgroundHighlightsVersion, activeLayers.contains { $0.region == .background && $0.adjustments.usesHighlights }),
                    (Self.maskStepsVersion, activeSelections.contains { !$0.steps.isIdentity }), (Self.layersVersion, !layers.isEmpty), (Self.maskHighlightsVersion, usesVersion16Masks), (Self.colorToolsVersion, usesColorTools),
                    (Self.orientationVersion, rotation != 0 || mirrored)]
        s.version = uses.filter(\.1).map(\.0).max() ?? Self.edgeAwareClarityVersion
        return s
    }

    /// How Lightsmith' edits were stored in Photos (`PHAdjustmentData`) before the library: still
    /// read from Auto's reference samples (their `.AAE` sidecars, `AutoReference`).
    public static let photosFormat = (identifier: "fujidrop.keepers.edit", version: "1")

    /// Whether it uses something new in version 32: Eyes' or Hair's halves apart, a People mask
    /// (`MaskRegion.people`, anywhere in a layer), or a mask's
    /// Shadows, colour editor, or Highlights on a region that had none before
    /// (`MaskRegion.hadHighlightsBefore32`). Not Temperature or Tint: version 31 already read and
    /// rendered them on any region, so Auto's (Skin, Sky) leave its edits open to it.
    var usesPortraitFormat: Bool {
        usesFacePairs || layers.contains { $0.selections.contains { $0.kind == .people } } || activeLayers.contains { layer in
            let a = layer.adjustments
            return a.usesShadows || a.usesStudio || (a.usesHighlights && !layer.region.hadHighlightsBefore32)
        }
    }

    /// `decode`, only for an edit made on the film engine (stocks, Light before the stock):
    /// earlier edits open on Standard with their tone sliders reset, so weren't made on it.
    /// Auto's ground truth (`docs/AUTO-PLAN.md`) takes only these.
    public static func decodeFilmEdit(_ data: Data) -> EditSettings? {
        guard let s = try? JSONDecoder().decode(EditSettings.self, from: data), s.version >= filmVersion else { return nil }
        return decode(data)
    }

    /// Nil when the data isn't ours or comes from a newer app (a newer version, or a stock this
    /// app doesn't have). Earlier versions open as the current one; those before the film engine
    /// (version 9) on Standard (the type's notes).
    public static func decode(_ data: Data) -> EditSettings? {
        guard let s = try? JSONDecoder().decode(EditSettings.self, from: data) else { return nil }
        return opened(s)
    }

    /// An edit from a newer app (a newer version, a stock this app doesn't have, or a refined
    /// stock's version it can't render): shown as it is, never written back, so an older app
    /// can't downgrade it. A refined stock's version not arrived yet isn't one: it's on its way.
    public var isFromNewerApp: Bool {
        version > Self.currentVersion || !knowsStock || hasUnreadableLayers
    }

    private var knowsStock: Bool {
        guard let id = refinedVersion else { return StockLibrary.stock(stock) != nil }
        return RefinedStocks.shared.version(id)?.isReadable ?? true
    }

    /// Brought up to this app's version when it can be, else as stored (a newer app's kept, so
    /// it isn't lost): for an edit kept alongside a recipe (an Auto baseline, an Auto miss).
    var openedOrStored: EditSettings { Self.opened(self) ?? self }
    /// For storage, a newer app's kept as it is (`openedOrStored`'s other half).
    var storedKeepingNewer: EditSettings { isFromNewerApp ? self : forStorage }

    /// `decode` for an edit already decoded (as a library variant's recipe is, inside its file).
    static func opened(_ decoded: EditSettings) -> EditSettings? {
        guard !decoded.isFromNewerApp else { return nil }
        var s = decoded
        if s.version < filmVersion {
            s.stock = StockLibrary.standardID
            (s.highlights, s.shadows, s.whites, s.blacks) = (0, 0, 0, 0)
            s.needsBaseExposure = true
        }
        s.version = currentVersion
        return s
    }
}

extension EditSettings {
    /// What `prepareForEditing(on:)` changed in an edit made long ago, for the editor to say.
    public enum OpeningChange: Sendable, Equatable {
        /// Made before the film stocks: opens on Neutral at a new edit's exposure (plus its own).
        case beforeFilmStocks
        /// Made on a burst stack Lightsmith no longer keeps: white balance and noise start again.
        case madeOnStack
    }

    /// The settings an edit opens with on `source`: `saved`, or a new edit's (`unedited`) when
    /// there's none, made ready (`prepareForEditing`); with what changed. Both editors and a
    /// paste (`PasteReading`) start from it.
    public static func opening(_ saved: EditSettings?, on source: EditRenderer.Source) -> (EditSettings, [OpeningChange]) {
        var start = saved ?? .unedited(source)
        let changes = start.prepareForEditing(on: source)
        return (start, changes)
    }

    /// Makes an edit ready to open on `source` (both editors, so an old recipe opens the same
    /// everywhere): the base exposure an edit from before the film stocks lacks, white balance
    /// and noise again for one made on a stack, and the lens one made before Vertical and
    /// Horizontal lacks (`focal35`; not said: it changes nothing until they're used). Returns
    /// what changed.
    public mutating func prepareForEditing(on source: EditRenderer.Source) -> [OpeningChange] {
        var changes: [OpeningChange] = []
        if focal35 == 0 { focal35 = source.focal35 }
        if distortionProfile == nil { distortionProfile = source.distortionProfile }
        if shadingProfile == nil { shadingProfile = source.shadingProfile }
        if needsBaseExposure {
            baseExposure = source.filmBaseExposure
            needsBaseExposure = false
            changes.append(.beforeFilmStocks)
        }
        if madeOnStack {
            temperature = nil
            tint = nil
            noise = source.tunedNoise
            madeOnStack = false
            changes.append(.madeOnStack)
        }
        return changes
    }
}

/// The editor's slider ranges, shared by the apps and the paste (which clamps to them).
public enum SliderRange {
    /// Most sliders.
    public static let standard: ClosedRange<Double> = -1...1
    public static let unit: ClosedRange<Double> = 0...1
    public static let exposure: ClosedRange<Double> = -3...3
    /// Straighten, in degrees.
    public static let straighten: ClosedRange<Double> = -15...15
    /// Vertical and Horizontal, in degrees.
    public static let upright: ClosedRange<Double> = -30...30
}
