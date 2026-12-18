import Foundation

/// A5 (`docs/AUTO-PLAN.md`, "Faces, subject and scene masks"): the owner's recipe in each region
/// the editor's masks find. Medians of the owner's 31 Neutral edits (`RegionTests`); which
/// regions get it follows where the owner used them:
/// - faces: on all 20 photos with faces found, none without; face size made no difference.
/// - background darkened with faces (the owner's newer edits; earlier ones lifted the subject);
///   the subject lifted without (small distant people: 3 of 4).
/// - sky and mountains only without faces (never touched in a portrait), and only when they
///   fill enough of the frame (sky 9 of 10 at ≥ 10 %, mountains 4 of 5 at ≥ 20 %).
public enum AutoRegionTuning {
    public static let faceEyes = 0.30, faceTeeth = 0.38, faceLips = 0.06
    /// Smooth Skin and Blemishes: the owner's pick (Dec 17; Smooth Skin was the edits' 0.21,
    /// before it evened redness only, and Blemishes came after them).
    public static let faceSkin = 0.30, faceBlemishes = 0.30
    /// Hair: the owner's pick (Dec 2), not from the edits (the slider came after them).
    public static let faceHair = 0.30
    /// Brow Shadow and Under Eyes (docs/EYE-SHADOWS-PLAN.md): they lift only what's darker than
    /// a face in good light, so Auto sets them on every face: Brow Shadow two thirds, Under Eyes
    /// (a retoucher's choice: taking them away changes how someone looks) a third. The owner's
    /// (Dec 16, with creases in Under Eyes; was 0.5 and 0.25; full takes 85 % of a shadow's
    /// depth away), to be tuned on their photos.
    public static let faceBrowShadow = 0.66, faceUnderEyes = 0.33
    /// The Skin mask's colour: a touch warmer and richer. Its warmth was Warmth +0.08 (a tint on
    /// the finished picture) until version 32; now the same shift in mireds on its Temperature
    /// (`temperature(forWarmth:)`), to be retuned (docs/PORTRAIT-PLAN.md, milestone 4).
    public static let skin = EditSettings.MaskAdjustments(temperature: temperature(forWarmth: 0.08), saturation: 0.04)

    /// A mask's Temperature (−1…1, `EditRenderer.Source.temperatureSliderMireds` per unit) that
    /// shifts the light by as many mireds as Warmth `w` did (its target neutral 6500 − 1500·w K
    /// from 6500 K): what Auto's Warmth became when masks lost Warmth (version 32).
    public static func temperature(forWarmth w: Double) -> Double {
        (1e6 / (6500 - 1500 * w) - 1e6 / 6500) / EditRenderer.Source.temperatureSliderMireds
    }
    /// A portrait's background: darker (the owner's median), and softer (owner, Dec 2: Texture
    /// −8, Clarity −6, for the owner's −7 Clarity).
    public static let background = EditSettings.MaskAdjustments(exposure: -0.13, clarity: -0.06, texture: -0.08)
    /// A portrait's subject: its detail only, for clothes and hair (owner, Dec 2; Texture 8 → 6,
    /// and it stops at skin).
    public static let portraitSubject = EditSettings.MaskAdjustments(clarity: 0.03, texture: 0.06, sharpening: 0.06)
    public static let subject = EditSettings.MaskAdjustments(exposure: 0.09, contrast: 0.03, clarity: 0.05)
    /// Sky: contrast and saturation always; warmth with its colour (a warm sky warmer, a blue one
    /// bluer), as Temperature (`temperature(forWarmth:)`, since version 32); dehaze with its haze
    /// (`sky(colour:)`).
    public static let skyContrast = 0.15, skySaturation = 0.10
    /// Warmth per unit of the sky's warm–cool colour beyond `skyWarmthDeadBand` (L*a*b* along
    /// the orange–blue axis, `skyWarmness`), held to ±`skyWarmthCap`. The owner's: dusk sky
    /// (+31) +0.13, deep blue (−20) −0.10.
    public static let skyWarmthPerUnit = 0.005, skyWarmthDeadBand = 8.0, skyWarmthCap = 0.12
    /// Dehaze from `skyDehaze` (clear) to `skyDehaze + skyHazeDehaze` (pale, washed blue). Haze
    /// is the sky's paleness in Auto's picture: blue skies run from chroma ~30 (clear) to ~11
    /// (hazy: DSCF0934, the owner's most dehazed); a grey sky (chroma under ~4) is cloud, not haze.
    public static let skyDehaze = 0.03, skyHazeDehaze = 0.11
    public static let skyClearChroma = 28.0, skyHazyChroma = 12.0, skyGreyChroma = 4.0
    /// Exposure down to `skyWashedExposure` on a sky that's both hazy and bright (L* from
    /// `skyBright` up to `skyBright + skyBrightRange`): a washed-out sky. The owner pulled
    /// DSCF0934's (L* 94) down 0.52; "a little" (owner, Dec 2), so about half that.
    public static let skyWashedExposure = -0.30, skyBright = 85.0, skyBrightRange = 10.0
    /// Snow over this (Auto's reading) leaves the sky's exposure alone: the snow, as bright as
    /// the sky, makes for a well-exposed sky (owner, Dec 4). The Sky mask's edge doesn't grow
    /// over it either (`SkyRange`).
    public static let skySnowFloor = 0.5
    /// Without the sky's colour: the owner's medians.
    public static let sky = EditSettings.MaskAdjustments(contrast: 0.15, dehaze: 0.06, saturation: 0.10)

    /// The sky's warm–cool colour: L*a*b* along orange (+) to blue (−), hue 60°.
    public static func skyWarmness(_ lab: SIMD3<Double>) -> Double { 0.5 * lab.y + 0.866 * lab.z }

    /// How hazy the sky looks, 0 (clear or grey) … 1 (pale, washed blue).
    public static func skyHaze(_ lab: SIMD3<Double>) -> Double {
        let chroma = hypot(lab.y, lab.z)
        let blue = min(max((chroma - skyGreyChroma) / skyGreyChroma, 0), 1) * (skyWarmness(lab) < 0 ? 1 : 0)
        return blue * min(max((skyClearChroma - chroma) / (skyClearChroma - skyHazyChroma), 0), 1)
    }

    /// The sky's recipe for its colour in Auto's picture (L*a*b*); the medians without one.
    public static func sky(colour lab: SIMD3<Double>?, snow: Double = 0) -> EditSettings.MaskAdjustments {
        guard let lab else { return sky }
        let w = skyWarmness(lab)
        let beyond = max(abs(w) - skyWarmthDeadBand, 0) * (w < 0 ? -1 : 1)
        let warmth = min(max(beyond * skyWarmthPerUnit, -skyWarmthCap), skyWarmthCap)
        let haze = skyHaze(lab)
        let bright = min(max((lab.x - skyBright) / skyBrightRange, 0), 1)
        let exposure = snow > skySnowFloor ? 0 : skyWashedExposure * haze * bright
        return .init(exposure: exposure, contrast: skyContrast, dehaze: skyDehaze + skyHazeDehaze * haze,
                     temperature: temperature(forWarmth: warmth), saturation: skySaturation)
    }
    public static let mountains = EditSettings.MaskAdjustments(dehaze: 0.08)
    /// A landscape (no faces, sky over `skyCoverage`) pops a little more overall (owner, Dec 2):
    /// the owner added Dehaze on 6 of their 10 (+0.04 to +0.29); Saturation is the owner's ask.
    public static let landscapeDehaze = 0.08, landscapeSaturation = 0.05
    /// Share of the frame a region must cover to get its recipe.
    public static let skyCoverage = 0.10, mountainsCoverage = 0.20

    /// Detail (owner, Dec 2): a photo without portrait faces gets Texture and Clarity on the whole
    /// frame (a portrait none: its subject and background have their own). Sharpening +8 (Dec 9):
    /// the owner's own landscapes sharpened everything but the sky (an inverted Sky layer) +6 to
    /// +14, median +8, Texture median +9. None when the Subject is a person (`Found.subjectIsPerson`);
    /// the sky keeps its own, greenery none (`netSharpening`).
    public static let landscapeDetail = EditSettings.MaskAdjustments(clarity: 0.02, texture: 0.08, sharpening: 0.08)
    /// `landscapeDetail` for what was found: no Sharpening when the Subject is a person.
    public static func landscapeDetail(for found: AutoAdjust.Found) -> EditSettings.MaskAdjustments {
        var d = landscapeDetail
        if found.subjectIsPerson { d.sharpening = 0 }
        return d
    }
    /// Regions whose Sharpening in `regionDetail` stays what it is in a portrait, net of what
    /// `landscapeDetail` adds: the sky (sharpened, its grain shows) and greenery (twigs go crunchy).
    public static let netSharpening: Set<MaskRegion> = [.sky, .greenery]
    /// The Subject is a person when this share of it is in the Person mask too.
    public static let personSubjectShare = 0.25
    /// Every photo, in each region found (offsets on the whole frame's: `EditRenderer` adds them;
    /// only sliders the region shows, `MaskRegion.sliders`).
    /// Sky and mountains the owner's; the rest mild guesses: crisper where there's surface to
    /// show (buildings). Dec 2 review: the sky's Texture −25 (−5 left it +3 under a landscape's
    /// +8, crisping its grain; −25 for negative Texture's colour smoothing, the sky's mottling
    /// being mostly colour). Ground, water, animals and walls get nothing (owner, Dec 9): still
    /// found, but Auto adds no mask for them. Greenery only takes back the whole frame's
    /// Sharpening (on Apple's RAW sharpening, twigs went crunchy): no mask without it.
    public static let regionDetail: [(MaskRegion, EditSettings.MaskAdjustments)] = [
        (.sky, .init(clarity: 0.03, texture: -0.25, sharpening: -0.05)),
        (.mountains, .init(clarity: 0.02, sharpening: 0.05)),
        (.greenery, .init()),
        (.flowers, .init(texture: 0.03, sharpening: 0.03)),
        (.buildings, .init(clarity: 0.03, texture: 0.03, sharpening: 0.05)),
        (.vehicles, .init(clarity: 0.02, sharpening: 0.05)),
    ]
}

extension AutoAdjust {
    /// What the masks found, as the region recipe reads it.
    public struct Found: Sendable, Equatable {
        /// Faces found: each gets Face Enhance, even one cut off at the edge (DSCF4431).
        public var faces = 0
        /// The faces Auto's exposure counts (`Scene`: not at the frame's edge, enough skin):
        /// with any, it's a portrait (background darkened, no sky or landscape recipe).
        public var portraitFaces = 0
        public var subject = false
        /// Share of the frame (0 when not found).
        public var sky = 0.0, mountains = 0.0
        /// The sky's mean L*a*b* in Auto's picture, if measured.
        public var skyColour: SIMD3<Double>?
        /// How sure Auto is of snow (`SceneClass.snow`), 0 without a reading.
        public var snow = 0.0
        /// Share of the Subject that's people (`Scene.subjectPersonShare`), nil if not measured.
        public var personSubject: Double?
        /// Whether the Subject is a person: no whole-frame Sharpening.
        public var subjectIsPerson: Bool { (personSubject ?? 0) >= AutoRegionTuning.personSubjectShare }
        /// Every region found, for the detail recipe (any size).
        public var regions: Set<MaskRegion> = []
        /// Sky enough for the sky recipe and no portrait faces (`AutoRegionTuning.skyCoverage`).
        public var isLandscape: Bool { portraitFaces == 0 && sky >= AutoRegionTuning.skyCoverage }
        /// Faces Auto counts and a Subject found: a portrait the background is metered against.
        public var isPortrait: Bool { portraitFaces > 0 && subject }

        public init(faces: Int = 0, portraitFaces: Int? = nil, subject: Bool = false, sky: Double = 0, mountains: Double = 0,
                    regions: Set<MaskRegion> = []) {
            (self.faces, self.subject, self.sky, self.mountains) = (faces, subject, sky, mountains)
            self.portraitFaces = portraitFaces ?? faces
            self.regions = regions.union((sky > 0 ? [.sky] : []) + (mountains > 0 ? [.mountains] : []))
        }

        /// What `masks` found; every face counts toward a portrait until the `Scene` says otherwise.
        public init(_ masks: EditMasks) {
            faces = masks.faces?.faces.count ?? 0
            portraitFaces = faces
            subject = masks.has(.subject)
            sky = masks.has(.sky) ? masks.coverage(.sky) ?? 0 : 0
            mountains = masks.has(.mountains) ? masks.coverage(.mountains) ?? 0 : 0
            regions = masks.regions
            snow = masks.classes[.snow] ?? 0
        }
    }

    /// `s` with the region recipe wherever `found` says it belongs, and a note on each; regions
    /// it doesn't set are kept as they are.
    public static func regions(_ found: Found, on s: EditSettings) -> (settings: EditSettings, notes: [String]) {
        let before = s.sharpening
        var (s, notes) = recipe(found, on: s)
        // Auto's whole-frame Sharpening, whether this run or an earlier one added it (Auto again on
        // an edit it made keeps the detail it set): the edit's when it's `landscapeDetail`'s.
        let auto = abs(s.sharpening - AutoRegionTuning.landscapeDetail.sharpening) < 0.001
        detail(found, added: auto ? s.sharpening : s.sharpening - before, &s, &notes)
        return (s, notes)
    }

    /// The recipe but the regions' detail.
    private static func recipe(_ found: Found, on s: EditSettings) -> (settings: EditSettings, notes: [String]) {
        let r = AutoRegionTuning.self
        var s = s, notes: [String] = []
        if found.faces > 0 {
            (s.faceSkin, s.faceEyes, s.faceTeeth, s.faceLips) = (r.faceSkin, r.faceEyes, r.faceTeeth, r.faceLips)
            s.faceBlemishes = r.faceBlemishes
            s.faceHair = r.faceHair
            (s.faceBrowShadow, s.faceUnderEyes) = (r.faceBrowShadow, r.faceUnderEyes)
            s[.skin] = r.skin
            notes.append("faces (\(found.faces)): Face Enhance with blemishes, hair, brow shadow and under eyes, and skin warmth")
        }
        if found.portraitFaces > 0 {
            if found.subject {
                s[.background] = r.background
                s[.subject] = r.portraitSubject
                notes.append("background darkened and softened, subject's detail")
            }
            return (s, notes)
        }
        // Only where the edit hasn't set its own.
        if !s.detail.usesDetail { s.detail = r.landscapeDetail(for: found) }
        if found.subject {
            s[.subject] = r.subject
            notes.append("subject lifted")
        }
        if found.isLandscape {
            // Only where the edit hasn't set its own.
            if abs(s.dehaze) < 0.001 { s.dehaze = r.landscapeDehaze }
            if abs(s.saturation) < 0.001 { s.saturation = r.landscapeSaturation }
            notes.append(String(format: "landscape: dehaze %+.2f, saturation %+.2f", s.dehaze, s.saturation))
            let sky = r.sky(colour: found.skyColour, snow: found.snow)
            s[.sky] = sky
            notes.append(String(format: "sky (%.0f%%%@%@): exposure %+.2f, contrast %+.2f, saturation %+.2f, temperature %+.3f, dehaze %+.2f", found.sky * 100,
                                found.skyColour.map { String(format: ", L* %.0f, warmness %+.0f, haze %.2f", $0.x, r.skyWarmness($0), r.skyHaze($0)) } ?? "",
                                found.snow > r.skySnowFloor ? String(format: ", snow %.2f: not darkened", found.snow) : "",
                                sky.exposure, sky.contrast, sky.saturation, sky.temperature, sky.dehaze))
        }
        if found.mountains >= r.mountainsCoverage {
            s[.mountains] = r.mountains
            notes.append(String(format: "mountains (%.0f%%): dehaze", found.mountains * 100))
        }
        return (s, notes)
    }

    /// Every photo: each region found gets its Texture, Clarity and Sharpening
    /// (`AutoRegionTuning.regionDetail`, the sky's and greenery's Sharpening net of the `added`
    /// whole-frame Sharpening), keeping the rest of its recipe.
    private static func detail(_ found: Found, added: Double, _ s: inout EditSettings, _ notes: inout [String]) {
        for (region, var d) in AutoRegionTuning.regionDetail where found.regions.contains(region) {
            if AutoRegionTuning.netSharpening.contains(region) { d.sharpening -= added }
            s[region].detail = d
        }
        func three(_ a: EditSettings.MaskAdjustments) -> String {
            String(format: "%+.0f/%+.0f/%+.0f", a.texture * 100, a.clarity * 100, a.sharpening * 100)
        }
        var line = "detail (texture/clarity/sharpening): whole frame " + three(s.detail)
        if let share = found.personSubject { line += String(format: " (subject %.0f%% person)", share * 100) }
        for region in MaskRegion.allCases where s[region].usesDetail {
            line += ", \(region.rawValue) " + three(s[region])
        }
        notes.append(line)
    }
}
