import Foundation

extension AutoAdjust {
    /// One slider Auto changed, for its details sheet: the tool it's in, its name, and its value
    /// before and after as the editor shows it.
    public struct Change: Sendable, Identifiable, Equatable {
        public let tool: String
        public let name: String
        public let before: String
        public let after: String
        public var id: String { tool + "." + name }
    }

    /// Every slider that differs between `before` and `after`, in the editor's order: Light,
    /// Color, Face Enhance, Crop, Detail, then each mask region. −1…1 values shown ×100 as the sliders show
    /// them; exposure in EV; white balance in kelvin and tint units (nil: `asShot`).
    public static func changes(from before: EditSettings, to after: EditSettings,
                               asShot: (temperature: Double, tint: Double)) -> [Change] {
        var out: [Change] = []
        func add(_ tool: String, _ name: String, _ a: Double, _ b: Double, _ format: (Double) -> String) {
            if abs(a - b) > 0.0005 { out.append(Change(tool: tool, name: name, before: format(a), after: format(b))) }
        }
        let ev = { (x: Double) in String(format: "%+.2f EV", x) }
        let slider = { (x: Double) in String(format: "%+.0f", x * 100) }
        let unit = { (x: Double) in String(format: "%.0f", x * 100) }

        add("Light", "Exposure", before.exposure, after.exposure, ev)
        add("Light", "Highlights", before.highlights, after.highlights, slider)
        add("Light", "Shadows", before.shadows, after.shadows, slider)
        add("Light", "Contrast", before.contrast, after.contrast, slider)
        add("Light", "Dehaze", before.dehaze, after.dehaze, slider)
        // White balance shows at the top of Light.
        let shot = asShot
        let kelvin = { (k: Double) in abs(k - shot.temperature) < 0.5 ? String(format: "%.0f K (as shot)", k) : String(format: "%.0f K", k) }
        let tint = { (t: Double) in abs(t - shot.tint) < 0.05 ? String(format: "%+.0f (as shot)", t) : String(format: "%+.0f", t) }
        add("Light", "Temperature", before.temperature ?? shot.temperature, after.temperature ?? shot.temperature, kelvin)
        add("Light", "Tint", before.tint ?? shot.tint, after.tint ?? shot.tint, tint)

        add("Color", "Vibrance", before.vibrance, after.vibrance, slider)
        add("Color", "Saturation", before.saturation, after.saturation, slider)

        add("Face Enhance", "Skin", before.faceSkin, after.faceSkin, unit)
        add("Face Enhance", "Blemishes", before.faceBlemishes, after.faceBlemishes, unit)
        add("Face Enhance", "Eyes", before.faceEyes, after.faceEyes, unit)
        add("Face Enhance", "Teeth", before.faceTeeth, after.faceTeeth, unit)
        add("Face Enhance", "Lips", before.faceLips, after.faceLips, unit)
        add("Face Enhance", "Hair", before.faceHair, after.faceHair, unit)
        add("Face Enhance", "Brow Shadow", before.faceBrowShadow, after.faceBrowShadow, unit)
        add("Face Enhance", "Under Eyes", before.faceUnderEyes, after.faceUnderEyes, unit)

        let degrees = { (x: Double) in String(format: "%+.1f°", x) }
        add("Crop", "Straighten", before.shownStraighten, after.shownStraighten, degrees)
        add("Crop", "Vertical", before.shownVertical, after.shownVertical, degrees)
        add("Crop", "Horizontal", before.shownHorizontal, after.shownHorizontal, degrees)

        add("Detail", "Texture", before.texture, after.texture, slider)
        add("Detail", "Clarity", before.clarity, after.clarity, slider)
        add("Detail", "Sharpening", before.sharpening, after.sharpening, slider)

        for region in MaskRegion.allCases {
            let (a, b) = (before[region], after[region])
            let tool = "Mask: " + region.rawValue.capitalized
            add(tool, "Exposure", a.exposure, b.exposure, ev)
            add(tool, "Highlights", a.highlights, b.highlights, slider)
            add(tool, "Shadows", a.shadows, b.shadows, slider)
            add(tool, "Contrast", a.contrast, b.contrast, slider)
            add(tool, "Dehaze", a.dehaze, b.dehaze, slider)
            add(tool, "Clarity", a.clarity, b.clarity, slider)
            add(tool, "Texture", a.texture, b.texture, slider)
            add(tool, "Sharpening", a.sharpening, b.sharpening, slider)
            add(tool, "Temperature", a.temperature, b.temperature, slider)
            add(tool, "Tint", a.tint, b.tint, slider)
            add(tool, "Saturation", a.saturation, b.saturation, slider)
        }
        return out
    }
}
