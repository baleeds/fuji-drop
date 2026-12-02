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
    /// The Skin mask's colour: a touch warmer and richer.
    public static let skin = EditSettings.MaskAdjustments(warmth: 0.08, saturation: 0.04)
    public static let background = EditSettings.MaskAdjustments(exposure: -0.13, clarity: -0.07)
    public static let subject = EditSettings.MaskAdjustments(exposure: 0.09, contrast: 0.03, clarity: 0.05)
    public static let sky = EditSettings.MaskAdjustments(contrast: 0.15, dehaze: 0.06, saturation: 0.10)
    public static let mountains = EditSettings.MaskAdjustments(dehaze: 0.08)
    /// Share of the frame a region must cover to get its recipe.
    public static let skyCoverage = 0.10, mountainsCoverage = 0.20
}

extension AutoAdjust {
    /// What the masks found, as the region recipe reads it.
    public struct Found: Sendable, Equatable {
        public var faces = 0
        public var subject = false
        /// Share of the frame (0 when not found).
        public var sky = 0.0, mountains = 0.0

        public init(faces: Int = 0, subject: Bool = false, sky: Double = 0, mountains: Double = 0) {
            (self.faces, self.subject, self.sky, self.mountains) = (faces, subject, sky, mountains)
        }

        public init(_ masks: EditMasks) {
            faces = masks.faces?.faces.count ?? 0
            subject = masks.has(.subject)
            sky = masks.has(.sky) ? masks.coverage(.sky) ?? 0 : 0
            mountains = masks.has(.mountains) ? masks.coverage(.mountains) ?? 0 : 0
        }
    }

    /// `s` with the region recipe wherever `found` says it belongs, and a note on each; regions
    /// it doesn't set are kept as they are.
    public static func regions(_ found: Found, on s: EditSettings) -> (settings: EditSettings, notes: [String]) {
        let r = AutoRegionTuning.self
        var s = s, notes: [String] = []
        if found.faces > 0 {
            (s.faceSkin, s.faceEyes, s.faceTeeth, s.faceLips) = (r.faceSkin, r.faceEyes, r.faceTeeth, r.faceLips)
            s[.skin] = r.skin
            notes.append("faces (\(found.faces)): Face Enhance and skin warmth")
            if found.subject {
                s[.background] = r.background
                notes.append("background darkened")
            }
            return (s, notes)
        }
        if found.subject {
            s[.subject] = r.subject
            notes.append("subject lifted")
        }
        if found.sky >= r.skyCoverage {
            s[.sky] = r.sky
            notes.append(String(format: "sky (%.0f%%): contrast, saturation, dehaze", found.sky * 100))
        }
        if found.mountains >= r.mountainsCoverage {
            s[.mountains] = r.mountains
            notes.append(String(format: "mountains (%.0f%%): dehaze", found.mountains * 100))
        }
        return (s, notes)
    }
}
