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
    public static let faceSkin = 0.21, faceEyes = 0.30, faceTeeth = 0.38, faceLips = 0.06
    /// Hair: the owner's pick (Dec 2), not from the edits (the slider came after them).
    public static let faceHair = 0.30
    /// The Skin mask's colour: a touch warmer and richer.
    public static let skin = EditSettings.MaskAdjustments(warmth: 0.08, saturation: 0.04)
    /// A portrait's background: darker (the owner's median), and softer (owner, Dec 2: Texture
    /// −8, Clarity −6, for the owner's −7 Clarity).
    public static let background = EditSettings.MaskAdjustments(exposure: -0.13, clarity: -0.06, texture: -0.08)
    /// A portrait's subject: its detail only, for clothes and hair (owner, Dec 2; Texture 8 → 6,
    /// and it stops at skin).
    public static let portraitSubject = EditSettings.MaskAdjustments(clarity: 0.03, texture: 0.06, sharpening: 0.06)
    public static let subject = EditSettings.MaskAdjustments(exposure: 0.09, contrast: 0.03, clarity: 0.05)
    /// Sky: contrast and saturation always; warmth with its colour (a warm sky warmer, a blue one
    /// bluer); dehaze with its haze (`sky(colour:)`).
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
    public static func sky(colour lab: SIMD3<Double>?) -> EditSettings.MaskAdjustments {
        guard let lab else { return sky }
        let w = skyWarmness(lab)
        let beyond = max(abs(w) - skyWarmthDeadBand, 0) * (w < 0 ? -1 : 1)
        let warmth = min(max(beyond * skyWarmthPerUnit, -skyWarmthCap), skyWarmthCap)
        let haze = skyHaze(lab)
        let bright = min(max((lab.x - skyBright) / skyBrightRange, 0), 1)
        return .init(exposure: skyWashedExposure * haze * bright, contrast: skyContrast, dehaze: skyDehaze + skyHazeDehaze * haze,
                     warmth: warmth, saturation: skySaturation)
    }
    public static let mountains = EditSettings.MaskAdjustments(dehaze: 0.08)
    /// A landscape (no faces, sky over `skyCoverage`) pops a little more overall (owner, Dec 2):
    /// the owner added Dehaze on 6 of their 10 (+0.04 to +0.29); Saturation is the owner's ask.
    public static let landscapeDehaze = 0.08, landscapeSaturation = 0.05
    /// Share of the frame a region must cover to get its recipe.
    public static let skyCoverage = 0.10, mountainsCoverage = 0.20

    /// Detail (owner, Dec 2): a photo without portrait faces gets Texture and Clarity on the whole
    /// frame (a portrait none: its subject and background have their own).
    public static let landscapeDetail = EditSettings.MaskAdjustments(clarity: 0.02, texture: 0.08)
    /// Every photo, in each region found (offsets on the whole frame's: `EditRenderer` adds them;
    /// only sliders the region shows, `MaskRegion.sliders`).
    /// Sky, mountains and greenery the owner's; the rest mild guesses: crisper where there's
    /// surface to show (ground, buildings, fur), softer on plain walls. Dec 2 review: the sky's
    /// Texture −25 (−5 left it +3 under a landscape's +8, crisping its grain; −25 for negative
    /// Texture's colour smoothing, the sky's mottling being mostly colour), and no Sharpening
    /// on greenery (on Apple's RAW sharpening, twigs went crunchy).
    public static let regionDetail: [(MaskRegion, EditSettings.MaskAdjustments)] = [
        (.sky, .init(clarity: 0.03, texture: -0.25, sharpening: -0.05)),
        (.mountains, .init(clarity: 0.02, sharpening: 0.05)),
        (.greenery, .init(texture: 0.03)),
        (.flowers, .init(texture: 0.03, sharpening: 0.03)),
        (.water, .init(sharpening: 0.03)),
        (.buildings, .init(clarity: 0.03, texture: 0.03, sharpening: 0.05)),
        (.walls, .init(texture: -0.03)),
        (.ground, .init(clarity: 0.02, texture: 0.03, sharpening: 0.03)),
        (.vehicles, .init(clarity: 0.02, sharpening: 0.05)),
        (.animals, .init(clarity: 0.02, texture: 0.05, sharpening: 0.05)),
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
        /// Every region found, for the detail recipe (any size).
        public var regions: Set<MaskRegion> = []

        public init(faces: Int = 0, portraitFaces: Int? = nil, subject: Bool = false, sky: Double = 0, mountains: Double = 0,
                    regions: Set<MaskRegion> = []) {
            (self.faces, self.subject, self.sky, self.mountains) = (faces, subject, sky, mountains)
            self.portraitFaces = portraitFaces ?? faces
            self.regions = regions.union((sky > 0 ? [.sky] : []) + (mountains > 0 ? [.mountains] : []) + (subject ? [.subject, .background] : []))
        }

        /// What `masks` found; every face counts toward a portrait until the `Scene` says otherwise.
        public init(_ masks: EditMasks) {
            faces = masks.faces?.faces.count ?? 0
            portraitFaces = faces
            subject = masks.has(.subject)
            sky = masks.has(.sky) ? masks.coverage(.sky) ?? 0 : 0
            mountains = masks.has(.mountains) ? masks.coverage(.mountains) ?? 0 : 0
            regions = Set(MaskRegion.allCases.filter(masks.has))
        }
    }

    /// `s` with the region recipe wherever `found` says it belongs, and a note on each; regions
    /// it doesn't set are kept as they are.
    public static func regions(_ found: Found, on s: EditSettings) -> (settings: EditSettings, notes: [String]) {
        var (s, notes) = recipe(found, on: s)
        detail(found, &s, &notes)
        return (s, notes)
    }

    /// The recipe but the regions' detail.
    private static func recipe(_ found: Found, on s: EditSettings) -> (settings: EditSettings, notes: [String]) {
        let r = AutoRegionTuning.self
        var s = s, notes: [String] = []
        if found.faces > 0 {
            (s.faceSkin, s.faceEyes, s.faceTeeth, s.faceLips) = (r.faceSkin, r.faceEyes, r.faceTeeth, r.faceLips)
            s.faceHair = r.faceHair
            s[.skin] = r.skin
            notes.append("faces (\(found.faces)): Face Enhance with hair, and skin warmth")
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
        let d = r.landscapeDetail
        if abs(s.texture) < 0.001, abs(s.clarity) < 0.001, abs(s.sharpening) < 0.001 {
            (s.texture, s.clarity, s.sharpening) = (d.texture, d.clarity, d.sharpening)
        }
        if found.subject {
            s[.subject] = r.subject
            notes.append("subject lifted")
        }
        if found.sky >= r.skyCoverage {
            // Only where the edit hasn't set its own.
            if abs(s.dehaze) < 0.001 { s.dehaze = r.landscapeDehaze }
            if abs(s.saturation) < 0.001 { s.saturation = r.landscapeSaturation }
            notes.append(String(format: "landscape: dehaze %+.2f, saturation %+.2f", s.dehaze, s.saturation))
            let sky = r.sky(colour: found.skyColour)
            s[.sky] = sky
            notes.append(String(format: "sky (%.0f%%%@): exposure %+.2f, contrast %+.2f, saturation %+.2f, warmth %+.2f, dehaze %+.2f", found.sky * 100,
                                found.skyColour.map { String(format: ", L* %.0f, warmness %+.0f, haze %.2f", $0.x, r.skyWarmness($0), r.skyHaze($0)) } ?? "",
                                sky.exposure, sky.contrast, sky.saturation, sky.warmth, sky.dehaze))
        }
        if found.mountains >= r.mountainsCoverage {
            s[.mountains] = r.mountains
            notes.append(String(format: "mountains (%.0f%%): dehaze", found.mountains * 100))
        }
        return (s, notes)
    }

    /// Every photo: each region found gets its Texture, Clarity and Sharpening
    /// (`AutoRegionTuning.regionDetail`), keeping the rest of its recipe.
    private static func detail(_ found: Found, _ s: inout EditSettings, _ notes: inout [String]) {
        var set: [String] = []
        for (region, d) in AutoRegionTuning.regionDetail where found.regions.contains(region) {
            (s[region].texture, s[region].clarity, s[region].sharpening) = (d.texture, d.clarity, d.sharpening)
            set.append(region.rawValue)
        }
        func three(_ t: Double, _ c: Double, _ sh: Double) -> String {
            String(format: "%+.0f/%+.0f/%+.0f", t * 100, c * 100, sh * 100)
        }
        var line = "detail (texture/clarity/sharpening): whole frame " + three(s.texture, s.clarity, s.sharpening)
        for region in [MaskRegion.subject, .background] + AutoRegionTuning.regionDetail.map(\.0) where s[region].usesDetail {
            let a = s[region]
            line += ", \(region.rawValue) " + three(a.texture, a.clarity, a.sharpening)
        }
        notes.append(line)
    }
}
