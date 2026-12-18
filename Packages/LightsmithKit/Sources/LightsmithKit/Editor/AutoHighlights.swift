import CoreImage
import Foundation

/// Auto's Skin and Windows Highlights (`docs/AUTO-PLAN.md`, "Skin and window highlights"), after
/// the region recipe, measured in Auto's picture with its masks.
///
/// - Skin: Auto's exposure holds the lightest face's 95th percentile under the skin cap; glare
///   and direct sun on a nose or forehead sit above that (DSCF0003: 76 at the 95th, 89 at the
///   99.5th). Skin's Highlights bring the skin's top (`skinTop`) to `skinTarget`,
///   so the face keeps its own contrast and only the hot spots come down. Measured on the faces'
///   skin (the face models', as the cap is), not the Skin mask, which in flat light takes in
///   white clothes (DSCF6405's dress); the slider then acts on all the skin.
/// - Windows: first their own white balance, for the light outside (`AutoWindowBalance.swift`);
///   then a view outside that's blown in Auto's picture (`windowBlown`) is brought down
///   until it isn't, by Exposure and Highlights together (`windowExposure`, `windowHighlights`
///   per unit of strength): bright still, as the view from a room is, but with its detail.
public enum AutoHighlightTuning {
    /// The skin's top: this percentile of the Skin mask's luma (0–100, as the waveform shows it).
    public static let skinTop = 0.995
    /// Where the skin's top is brought to, plus the light's raise (`Offsets.skinTop`: sun and
    /// beach, owner: blown skin in contrasty sun is fine) and `skinRaiseShare` of what mixed
    /// complexions raised the skin cap by, the whole held to `AutoTuning.skinCapMax`. Glare on
    /// sunlit skin still comes down (owner, Dec 4: the beach, DSCF0765, should get it). Owner,
    /// Dec 6: 80, set on its own (it was the skin cap plus 3, 82, until the cap went from 79 to
    /// 75); the light's raise moved here from exposure's skin cap.
    public static let skinTarget = 80.0
    public static let skinRaiseShare = 0.5
    /// Skin's Highlights at full strength (Auto only pulls down).
    public static let skinHighlights = -1.0
    /// The share of the solved Skin Highlights Auto keeps (owner, Dec 4: the full amount, which
    /// brings the skin's top all the way to the target, was a little strong).
    public static let skinShare = 0.8
    /// Skin or windows covering less of the trial picture than this (pixels) are left alone.
    static let minPixels = 40
    /// A window region counts as blown when this percentile of its luma is over `windowBlown`;
    /// it's brought down until that percentile reaches `windowTarget`.
    public static let windowPercentile = 0.90
    public static let windowBlown = 95.0
    public static let windowTarget = 88.0
    /// Exposure and Highlights at full strength; Auto solves the strength, 0…1.
    public static let windowExposure = -3.0
    public static let windowHighlights = -0.8
    /// Windows covering less of the frame than this are left alone (a glint, a far pane).
    public static let windowCoverage = 0.005
}

extension AutoAdjust.Result {
    /// With Skin's and Windows' Highlights where Auto's picture needs them (`AutoHighlightTuning`).
    /// As it is without the scene Auto measured.
    public func withMaskHighlights(_ masks: EditMasks, progress: AutoAdjust.Progress? = nil) -> AutoAdjust.Result {
        guard let scene else { return self }
        let t = AutoHighlightTuning.self
        var edit = self.edit, notes = self.notes
        if masks.has(.skin), masks.faces != nil, !scene.faces.isEmpty {
            progress?("Bringing back the skin's highlights")
            let plain = AutoTuning.targets.skinCap
            let target = min(t.skinTarget + skinTop + t.skinRaiseShare * max(skinCap - plain, 0), AutoTuning.skinCapMax)
            let apply = { (e: inout EditSettings, u: Double) in e[.skin].highlights = t.skinHighlights * u }
            if let found = strength(target, Array(scene.faceSkin.joined()), percentile: t.skinTop, edit: edit, masks: masks, apply) {
                apply(&edit, found.strength * t.skinShare)
                notes.append(String(format: "skin's top %.0f over %.0f (%.0f, %+.0f the light, cap raised to %.0f by faces): skin highlights %+.0f",
                                    found.start, target, t.skinTarget, skinTop, skinCap, edit[.skin].highlights * 100))
            }
        }
        if masks.has(.windows), (masks.coverage(.windows) ?? 0) >= t.windowCoverage {
            // The view's own light first, so its highlights are measured as it will look.
            let pixels = scene.pixels(in: .windows, masks: masks)
            let view = balancingWindows(pixels, scene: scene, masks: masks, edit: &edit, notes: &notes)
            progress?("Bringing back the view through the windows")
            let apply = { (e: inout EditSettings, u: Double) in
                (e[.windows].exposure, e[.windows].highlights) = (t.windowExposure * u, t.windowHighlights * u)
            }
            if let found = strength(t.windowTarget, over: t.windowBlown, pixels, percentile: t.windowPercentile, start: view,
                                    edit: edit, masks: masks, apply) {
                apply(&edit, found.strength)
                notes.append(String(format: "windows blown (%.0f at the %.0fth): exposure %+.2f, highlights %+.0f", found.start,
                                    t.windowPercentile * 100, edit[.windows].exposure, edit[.windows].highlights * 100))
            }
        }
        var result = self
        (result.edit, result.notes) = (edit, notes)
        return result
    }

    /// The strength (0…1) where the luma at `percentile` of `pixels` in Auto's picture (`edit`
    /// with `set` at that strength, falling with it) reaches `target`, `start` and `full` being
    /// it at 0 and 1 (measured, unless known); nil unless the start is over `threshold`
    /// (`target` when nil), too few pixels, or no scene.
    func strength(_ target: Double, over threshold: Double? = nil, _ pixels: [Int], percentile: Double, start known: Double? = nil,
                  full knownFull: Double? = nil, edit: EditSettings, masks: EditMasks,
                  _ set: @escaping (inout EditSettings, Double) -> Void) -> (strength: Double, start: Double)? {
        guard let scene, pixels.count >= AutoHighlightTuning.minPixels else { return nil }
        let f = { (u: Double) -> Double in
            var e = edit
            set(&e, u)
            return scene.luma(self.values, edit: e, masks: masks, at: pixels, percentile: percentile)
        }
        let start = known ?? f(0)
        guard start > (threshold ?? target + 0.5) else { return nil }
        return (Self.solve(start: start, full: knownFull, target: target, f), start)
    }

    /// The strength in 0…1 where `f` (falling as it rises; `start` at 0, `full` at 1 if known)
    /// reaches `target`: secant steps from the full strength; the full strength if even that doesn't.
    private static func solve(start: Double, full known: Double? = nil, target: Double, _ f: (Double) -> Double) -> Double {
        let full = known ?? f(1)
        guard full < target else { return 1 }
        var (a, fa) = (0.0, start), (b, fb) = (1.0, full)
        for _ in 0..<5 {
            let c = a + (target - fa) * (b - a) / (fb - fa)
            let fc = f(c)
            if abs(fc - target) < 0.5 { return c }
            if fc > target { (a, fa) = (c, fc) } else { (b, fb) = (c, fc) }
        }
        return a + (target - fa) * (b - a) / (fb - fa)
    }
}

extension AutoAdjust.Scene {
    /// The trial picture's pixels (indices) over half in `region`'s mask, laid over Auto's plain
    /// picture: the mask doesn't move with the sliders Auto tries, so it's measured once.
    func pixels(in region: MaskRegion, masks: EditMasks) -> [Int] {
        let m = mask(region, masks: masks)
        return m.indices.filter { m[$0] > 0.5 }
    }

    /// `region`'s mask over the trial picture (0…1 per pixel, row by row); empty without one.
    func mask(_ region: MaskRegion, masks: EditMasks) -> [Float] {
        self.masks([region], masks: masks).first ?? []
    }

    /// The `regions`' masks (those found, in order) over the trial picture, as `mask` makes
    /// them, along one guide.
    func masks(_ regions: [MaskRegion], masks: EditMasks) -> [[Float]] {
        let (_, guide) = EditRenderer.finishWithGuide(decoded, settings: base, analysis: analysis, masks: masks)
        return EditRenderer.maskImages(regions, masks: masks, guide: guide).map { _, mask in
            var m = [Float](repeating: 0, count: width * height)
            EditRenderer.context.render(mask, toBitmap: &m, rowBytes: width * 4, bounds: decoded.extent.integral, format: .Rf, colorSpace: nil)
            return m
        }
    }

    /// Share of the Subject that's people (both masks over half), nil without both: whether the
    /// Subject is a person.
    func subjectPersonShare(masks: EditMasks) -> Double? {
        guard masks.has(.subject), masks.has(.person) else { return nil }
        let both = self.masks([.subject, .person], masks: masks)
        guard both.count == 2 else { return nil }
        let (subject, person) = (both[0], both[1])
        var inSubject = 0, overlap = 0
        for i in subject.indices where subject[i] > 0.5 {
            inSubject += 1
            if person[i] > 0.5 { overlap += 1 }
        }
        return inSubject == 0 ? nil : Double(overlap) / Double(inSubject)
    }

    /// The luma (0–100) at `percentile` of `pixels` (non-empty indices into the trial picture)
    /// in Auto's picture: `values` on Auto's Neutral decode, with `edit`'s masks (and only those).
    func luma(_ values: AutoAdjust.Values, edit: EditSettings, masks: EditMasks, at pixels: [Int], percentile p: Double) -> Double {
        Double(percentile(regionLumas(values, edit: edit, masks: masks, at: pixels), p))
    }

    /// The luma (0–100) of each of `pixels` (indices into the trial picture) in Auto's picture,
    /// as `luma(_:edit:masks:at:percentile:)` makes it.
    func regionLumas(_ values: AutoAdjust.Values, edit: EditSettings, masks: EditMasks, at pixels: [Int]) -> [Float] {
        var s = values.applied(to: base)
        s.copy(.masks, from: edit)
        s.linearMaskBlend = edit.linearMaskBlend
        s.drawnLightBlend = edit.drawnLightBlend
        let picture = EditRenderer.finish(EditRenderer.approximate(decoded, decodedWith: base, as: s, source: source),
                                          settings: s, analysis: analysis, masks: masks)
        var px = [UInt8](repeating: 0, count: width * height * 4)
        EditRenderer.context.render(picture, toBitmap: &px, rowBytes: width * 4, bounds: decoded.extent.integral, format: .RGBA8,
                                    colorSpace: SRGB.space)
        return pixels.map { Self.luma(px, $0) }
    }
}
