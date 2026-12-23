import CoreImage
import Foundation

/// Auto's tunable constants (`docs/AUTO-PLAN.md`), in one place.
public enum AutoTuning {
    /// How far Auto may move each value from where an edit opens (slider units are −1…1).
    /// Highlights only ever goes down, Shadows only up.
    public static let exposureCap = 2.5
    public static let highlightsRange = -0.70...0
    public static let shadowsRange = 0...0.60
    public static let vibranceRange = -0.20...0.25
    /// Push and recover (the owner's own technique, Dec 22, `docs/AUTO-PLAN.md`, Exposure;
    /// `ContrastMode.pushRecover`): Contrast pushed until either end starts to crush, at most
    /// `pushCap` (held back on fog by its confidence), then Shadows and Highlights bring back
    /// what crushed. Crushed: a pixel of the trial picture (512 px, so a glint barely counts)
    /// within `crushMargin` luma (0–100) of the stock's own black or white (its curve at the
    /// ends, as the edit calls it). Starting to crush: `pushShare` more of the frame there than
    /// before the push (on the samples 1–25 % already sits there at Contrast 0: night, deep
    /// shade, skies). Brought back: blacks to where they were (a night or a low-key frame keeps
    /// its black), whites to where they were or `whiteShare`, the less. The cap from blind pairs
    /// (Dec 22): at 0.8 pushes over +0.55 lost 9 to 1, +0.30 to +0.55 won 7 to 3.
    public static let pushCap = 0.5, pushShare = 0.01, whiteShare = 0.01, crushMargin = 2.0
    /// What recovery leaves of the frame over its target: Shadows barely moves the deepest
    /// blacks (the stock's toe, black protection), so to the tenth of a percent it went to its
    /// end on 16 of 69 samples, undoing the push.
    public static let recoverSlack = 0.003
    /// Recover, then stretch (the owner, Dec 22: "where I pulled highlights and shadows way back,
    /// I added a little contrast to stretch the image back"; `ContrastMode.stretch`): after Auto's
    /// Highlights and Shadows, Contrast `stretchShare` of their recovery (Highlights down plus
    /// Shadows up), at most `stretchCap` (the push's cap, from its blind pairs). Not measured from
    /// the picture: p10–p90 spread narrows with Contrast on dark frames and barely moves on wide
    /// ones. On the still life +0.13 for Highlights −0.28 put back all the spread it took (nearest
    /// the iPhone there), a share of 0.5, but that gave +0.11–0.15 on most samples, too little to
    /// see; 1.0 puts most in the +0.2–0.3 the push's pairs held. Starting values (Dec 22), for
    /// blind pairs.
    public static let stretchShare = 1.0, stretchCap = 0.5
    /// White balance: in mireds from as-shot, and tint units.
    public static let temperatureCapMireds = 150.0
    public static let tintCap = 30.0
    /// The meter from the owner's 23 Neutral edits (`MeterDataTests` and `AutoFitDataTests` dump
    /// what it was fitted on; leave-one-out error 0.38 EV). Highlights and Shadows refitted on 33
    /// (Dec 1: the newer edits pull highlights harder and lift shadows less; leave-one-out 10.7
    /// and 9.5).
    public static let targets = AutoAdjust.Targets(highlights: .init(intercept: -0.064, slope: 0.056),
                                                   shadows: .init(intercept: 0.010, slope: -0.059), skinCap: 75,
                                                   meter: .init(intercept: 0.711, mean: -0.170, brightEnd: -0.405),
                                                   vibrance: 0)
    /// Faces whose centre is this close to the frame's edge (fraction of each side) don't cap
    /// exposure: usually people cut off at the edge, not the subject (DSCF4431).
    public static let faceEdgeMargin = 0.08
    /// The skin cap with its raise for mixed complexions (`skinSpreadShare`), and Skin's
    /// Highlights' target with the light's raise (`Offsets.skinTop`), are held at or under this.
    public static let skinCapMax = 90.0
    /// White balance (A4): where the owner's edits put the skin's yellow edge on the vectorscope
    /// (`Scene.skinHue`, a few degrees over `Scopes.skinToneAngle`): 127° ± 5.0 on 17 portraits
    /// (not the sunset or the firelight), from 124° ± 7.8 as shot.
    public static let skinHueEdge = 127.0
    /// Only skin's edge this far off the line moves the white balance by the edge (a cast the
    /// camera missed, like stage light): the owner's own edges scatter ±5°, about ±15 mireds,
    /// more than the camera's error, so near the line the light's lean does better (Dec 1).
    /// Inside it, the chroma rule (`skinChromaRange`) can still move it.
    public static let skinHueDeadBand = 6.0
    /// Skin's chroma (`SkinHue.chroma`, median ×100), for skin whose edge is inside the dead
    /// band: Auto warms skin paler than this and cools skin richer, by temperature (owner's
    /// portraits, Dec 6: pale skin in flat light, 5–8, was warmed to 8–11; between, left alone).
    /// Rich tungsten skin (21–25) usually sits yellow of the band, where cooling it to the line
    /// brings its chroma down too (the owner's: to about 18); red skin keeps at least the floor.
    public static let skinChromaRange = 8.0...18.0
    /// Skin red of the line moves toward it by at most this (degrees): the owner's far-off
    /// portraits moved about 16° and stopped short (DSCF3757 97° → 114°, DSCF2828 101° → 118°,
    /// DSCF4489 96° → 112°), with tint toward green holding the chroma.
    public static let skinEdgeMaxMove = 16.0
    /// The skin rules' tint toward green is this share of what they solve for, and at most
    /// `skinGreenCap` (tint units from as shot). Owner, Dec 10, from blind pairs on 68 photos:
    /// full and half the green told apart no better than chance (6 to 8, both repeats flipped),
    /// both preferred to the camera (half 13 to 2); at the far end (−16 to −19: DSCF1168, 1817,
    /// 4840) half won 3 of 3, DSCF7376's −21 the exception.
    public static let skinGreenShare = 0.8
    public static let skinGreenCap = 12.0
    /// Moves the owner's eye finds about as visible: 15 mireds and 6 tint (blind pairs, Dec 10:
    /// each told from the camera's as often). Skin yellow of the band goes to the line by the
    /// least visible move in these units (`leastVisibleEdgeSolve`, Dec 20): the owner corrects
    /// it with magenta as well as cooling (DSCF3339 tint +12; DSCF3657 −13 mireds, +5).
    /// Its magenta at most this, as the green (`skinGreenCap`); temperature does the rest.
    public static let skinMagentaCap = 12.0
    public static let visibleMireds = 15.0
    public static let visibleTint = 6.0
    /// What counts as skin colour (`Scene.skinHue`): luma (0–100) away from black and clipping,
    /// and hues between red and yellow (past those it's lips, eyes or noise), degrees from +Cb.
    static let skinHueLuma = 15.0...90.0
    static let skinHueAngles = 45.0...200.0
    /// With several faces, the cap on the lightest rises by this share of the spread between the
    /// lightest and the darkest skin (Dec 1, the owner's 33 edits): where complexions mix, the
    /// owner exposes for the group and the lightest face goes bright (DSCF3478, 1660, 0765, 0831).
    /// 0.33 → 0.28 EV on all 33, 0.41 → 0.24 on the ten with several faces; the cap on the
    /// lightest, the largest or the median face did worse. It can't tell complexion from a face
    /// in shadow (DSCF0659, 0.18 → 0.57).
    public static let skinSpreadShare = 0.5
    /// The meter's grid: cells on the long edge, the range each cell's mean is held to (stops
    /// from mid-grey), the bright end's percentile, and the centre weighting when Vision finds
    /// no subject (Gaussian, sigma as a fraction of each side).
    static let meterCells = 96
    static let meterRange = -6.0...3.0
    static let meterBrightEnd = 0.95
    /// The bright end the meter's correction uses (compensation undone) is held at or under
    /// this: the top of the range it was fitted on. Beyond it the correction would extrapolate;
    /// readings that high were sky and specks through trees (DSCF3099, +3.7), not highlights.
    static let meterBrightEndMax = 3.0
    static let meterCentreSigma = 0.3

    /// Scene rules (A8, `docs/AUTO-PLAN.md`): offsets to Auto's result by light and content,
    /// each weighted by the classifier's confidence, sliders in slider units (−1…1).
    ///
    /// Tested against the owner's 18 labelled edits (`SceneRuleTests`): the meter and the
    /// dark-end lines already carry what sun, shade, golden hour and indoor asked of the plan's
    /// table (sun's deeper shadows already get more Highlights and Shadows), and Vibrance never
    /// moved with the light, so those rules are zero. What the edits still asked for: overcast
    /// brighter (2 photos), dusk darker (1). Snow has no rule: Vision flagged two of the edits as
    /// snow and the owner took both slightly darker, not the plan's +0.75 (the meter's bright
    /// end already handles a high-key frame); it's still classified, for the log. Night, fog,
    /// fire and stage have nothing to test against yet: the plan's values, unproven. Contrast and
    /// white balance wait (Auto doesn't set Contrast; white balance is A4).
    public static let sceneRules: [AutoAdjust.SceneClass: AutoAdjust.Offsets] = [
        // Owner: in bright contrasty sun (and on a beach) blown skin is fine, expected without HDR:
        // Skin's Highlights leave more of it (skinTop); exposure holds faces to the plain cap (Dec 6).
        // White balance (warmth, mireds warmer than as shot): the owner's edits by light (Dec 1):
        // sun as shot or a nudge (+3 beats 0: the classifier spreads sun photos onto shade and
        // golden), shade +19 to +21 every time, golden and dusk warmer still. Shade has no lean
        // (owner, Dec 6): its portraits' warmth comes from the skin rules (`whiteBalance`).
        .sun: .init(exposure: 0.20, skinTop: 10, warmth: 3),
        .shade: .init(exposure: 0.40),
        // The skin's move toward its edge held back (skinHeld): indoor 30 % (owner, Dec 1: keep
        // some tungsten), golden half, dusk and fire all of it (their mood).
        .golden: .init(warmth: 9, skinHeld: 0.5),
        .indoor: .init(exposure: -0.15, skinHeld: 0.3),
        .beach: .init(skinTop: 10),
        // Overcast (Dec 2): flat light has little range, so less shadow lift; the owner lifted
        // less than Auto on all six (−4 to −20). The +0.25 EV it had came from two no-subject
        // frames (the meter's weak spot, not the light); the portraits asked for nothing.
        .overcast: .init(shadows: -0.10),
        .dusk: .init(exposure: -0.40, warmth: 5, skinHeld: 1),
        .night: .init(exposure: -0.85, highlights: -0.20),
        .fog: .init(exposure: 0.30),
        .fire: .init(exposure: -0.30, skinHeld: 1),
        .stage: .init(exposure: -0.30, highlights: -0.20),
    ]
}

/// Auto (`docs/AUTO-PLAN.md`): solves the editor's own sliders for a photo (Exposure,
/// Highlights, Shadows, white balance, Vibrance), measured on Neutral whatever the edit's stock
/// (`solve`). It writes slider values, so an Auto edit is an ordinary edit; everything else in
/// the edit is kept.
///
/// A1: Highlights and Shadows from the subject's dark end; Exposure from a subject meter (`Meter`):
/// the camera's exposure compensation undone, corrected by Vision's subject (its brightness and
/// its own bright end), the lightest face's skin capped; Vibrance from the scene rules alone.
/// A4: white balance from the camera's, leaned by the light, and moved to put skin on its edge
/// where it sits far off.
private func clamp(_ x: Double, _ r: ClosedRange<Double>) -> Double { min(max(x, r.lowerBound), r.upperBound) }

public enum AutoAdjust {
    /// What Auto sets.
    public struct Values: Equatable, Sendable, Codable {
        /// Stops on top of the edit's base exposure.
        public var exposure: Double = 0
        public var highlights: Double = 0
        public var shadows: Double = 0
        public var vibrance: Double = 0
        /// Nil: as the edit has it.
        public var contrast: Double?
        /// Shadows' share on the frame's areas (`EditSettings.shadowsLocal`); nil: as it was.
        public var shadowsArea: Double?
        /// Nil: as shot.
        public var temperature: Double?
        public var tint: Double?

        public init() {}

        public init(_ s: EditSettings) {
            exposure = s.exposure
            highlights = s.highlights
            shadows = s.shadows
            vibrance = s.vibrance
            contrast = s.contrast
            shadowsArea = s.shadowsLocal
            temperature = s.temperature
            tint = s.tint
        }

        /// `s` with these values, everything else kept.
        public func applied(to s: EditSettings) -> EditSettings {
            var s = s
            (s.exposure, s.highlights, s.shadows, s.vibrance) = (exposure, highlights, shadows, vibrance)
            if let shadowsArea { s.shadowsLocal = shadowsArea }
            if let contrast { s.contrast = contrast }
            (s.temperature, s.tint) = (temperature, tint)
            return s
        }

        /// Within Auto's caps (`AutoTuning`), white balance measured from the as-shot values.
        public func limited(asShotTemperature: Double, asShotTint: Double) -> Values {
            let t = AutoTuning.self
            var v = self
            v.exposure = clamp(exposure, -t.exposureCap...t.exposureCap)
            v.highlights = clamp(highlights, t.highlightsRange)
            // On the areas (`shadowsArea`), Shadows deepens: as far as Darks reaches.
            v.shadows = shadowsArea == nil ? clamp(shadows, t.shadowsRange) : clamp(shadows, -1...t.shadowsRange.upperBound)
            v.vibrance = clamp(vibrance, t.vibranceRange)
            v.contrast = contrast.map { clamp($0, -1...1) }
            if let k = temperature {
                let asShot = 1e6 / asShotTemperature
                let mireds = clamp(1e6 / k, (asShot - t.temperatureCapMireds)...(asShot + t.temperatureCapMireds))
                v.temperature = 1e6 / max(mireds, 20)
            }
            if let tint { v.tint = clamp(tint, (asShotTint - t.tintCap)...(asShotTint + t.tintCap)) }
            return v
        }

    }

    /// What a scene looks like to Auto: the light (sun, shade… one class, blended by
    /// probability) and content flags (snow, fire… stacked on the light).
    public enum SceneClass: String, CaseIterable, Sendable, Codable {
        case sun, shade, overcast, golden, dusk, night, indoor
        case snow, beach, fog, fire, stage

        /// The light classes (one per photo, blended by probability); the rest are content.
        public static let lights: [SceneClass] = [.sun, .shade, .overcast, .golden, .dusk, .night, .indoor]
    }

    /// A scene rule's offsets to Auto's result.
    public struct Offsets: Equatable, Sendable {
        public var exposure = 0.0, highlights = 0.0, shadows = 0.0, vibrance = 0.0
        /// Raises Skin's Highlights' target (luma, 0–100; `AutoHighlightTuning.skinTarget`), the
        /// whole held to `AutoTuning.skinCapMax`. Exposure's skin cap is left alone.
        public var skinTop = 0.0
        /// White balance warmer than as shot, mireds: the light's lean.
        public var warmth = 0.0
        /// The share of the skin's white balance move held back (the light's mood), 0…1.
        public var skinHeld = 0.0
        public init(exposure: Double = 0, highlights: Double = 0, shadows: Double = 0, vibrance: Double = 0,
                    skinTop: Double = 0, warmth: Double = 0, skinHeld: Double = 0) {
            (self.exposure, self.highlights, self.shadows, self.vibrance) = (exposure, highlights, shadows, vibrance)
            (self.skinTop, self.warmth, self.skinHeld) = (skinTop, warmth, skinHeld)
        }

        /// The rules for `weights` (class → confidence, 0…1), each scaled by its weight and summed.
        public static func blended(_ weights: [SceneClass: Double],
                                   rules: [SceneClass: Offsets] = AutoTuning.sceneRules) -> Offsets {
            weights.reduce(into: Offsets()) { sum, w in
                guard let r = rules[w.key] else { return }
                sum.exposure += w.value * r.exposure
                sum.highlights += w.value * r.highlights
                sum.shadows += w.value * r.shadows
                sum.vibrance += w.value * r.vibrance
                sum.skinTop += w.value * r.skinTop
                sum.warmth += w.value * r.warmth
                sum.skinHeld += w.value * r.skinHeld
            }
        }

    }

    /// What Auto chose, and why (for the contact sheets and, later, the editor).
    public struct Result: Sendable {
        public let values: Values
        /// One line per decision, e.g. "exposure +0.62: compensation −0.67 undone; subject mean
        /// −1.40, bright end +1.10 stops".
        public internal(set) var notes: [String]
        /// The edit Auto was run on.
        var edit: EditSettings
        /// The photo as Auto measured it, for the regions' measurements in Auto's picture.
        let scene: Scene?
        /// The skin cap Auto held the lightest face to (luma, its raise for mixed complexions
        /// in), and the light's raise to Skin's Highlights' target (`Targets.skinTop`), for
        /// `withMaskHighlights`.
        var skinCap = AutoTuning.targets.skinCap
        var skinTop = 0.0
        /// The edit with Auto's values.
        public var settings: EditSettings { values.applied(to: edit) }
        /// The light and content Auto read (class → confidence).
        public var classes: [SceneClass: Double] { scene?.classes ?? [:] }

        /// With A5's region recipe (`AutoAdjust.regions`) where `found` says it belongs.
        public func withRegions(_ found: Found) -> Result {
            let r = AutoAdjust.regions(found, on: edit)
            var result = self
            result.edit = r.settings
            result.notes += r.notes
            return result
        }

        /// With the region recipe on what `masks` found, the sky's colour measured in the
        /// picture Auto made; then Skin's and Windows' Highlights (`withMaskHighlights`).
        /// `skyPull`: whether a white sky is pulled until its detail is back after the recipe
        /// (`AutoSky`; on, `AutoSkyTuning.enabled`, since the owner checked it, Dec 8).
        /// `backgroundPull`: whether a bright background behind people is pulled back
        /// (`AutoBackground`; off, `AutoBackgroundTuning.enabled`, Dec 21).
        /// `upright`: whether the photo is straightened by its lines (`AutoUpright`).
        public func withRegions(_ masks: EditMasks, skyPull: Bool = AutoSkyTuning.enabled,
                                backgroundPull: Bool = AutoBackgroundTuning.enabled,
                                upright: Bool = AutoUprightTuning.enabled, progress: Progress? = nil) -> Result {
            var found = Found(masks)
            if let scene {
                found.portraitFaces = scene.faces.count
                // Only read where it's used: Auto's whole-frame detail (`AutoRegionTuning.landscapeDetail`).
                if found.portraitFaces == 0, !edit.detail.usesDetail { found.personSubject = scene.subjectPersonShare(masks: masks) }
            }
            if found.sky > 0, let map = masks.scene?.maps[.sky] {
                progress?("Measuring the sky's colour and haze")
                found.skyColour = scene?.colour(values, in: map)
            }
            var r = withRegions(found)
            if skyPull { r = r.withSkyPull(masks, found: found, progress: progress) }
            if backgroundPull { r = r.withBackgroundPull(found: found) }
            if upright { r = r.withUpright(masks, progress: progress) }
            return r.withMaskHighlights(masks, progress: progress)
        }
    }

    /// What Auto aims for (`docs/AUTO-PLAN.md`, A1), from the owner's Neutral edits. Luma is as
    /// the waveform shows it (Rec.709 of the picture, 0–100).
    /// How Auto sets Contrast against Highlights and Shadows (`Targets.contrastMode`).
    public enum ContrastMode: Sendable, Equatable {
        /// Highlights and Shadows from their fit (and Shadows on the areas); Contrast left.
        case fit
        /// Contrast pushed to the crush point, Shadows and Highlights recovering (`AutoTuning.pushCap`).
        case pushRecover
        /// As `fit`, then Contrast in proportion to the recovery (`AutoTuning.stretchShare`).
        case stretch
    }

    public struct Targets: Sendable, Equatable {
        /// Highlights and Shadows from how dark the subject's shadows sit at Auto's exposure
        /// (`Meter.darkEnd`, stops from mid-grey): the deeper, the more of the range needs
        /// compressing. Leave-one-out against the owner's 23 edits: Highlights 10.1, Shadows 9.5
        /// (slider ×100), from 12.9 and 11.7 for their constant style (−0.19 / +0.20).
        public var highlights: ToneFit
        public var shadows: ToneFit
        /// The lightest face's skin (95th percentile) stays at or under this.
        public var skinCap: Double
        public var meter: MeterFit
        /// Vibrance before the scene rules' offsets: 0. The owner set +6 on Neutral because it
        /// lacks colour; new edits open on Classic, which has its own, and films have theirs
        /// (Dec 2), so Auto no longer adds it.
        public var vibrance: Double
        /// White balance, from the scene rules (`adjusted(for:)`): the light's lean (mireds warmer
        /// than as shot) and the share of the skin's move to its edge that Auto makes.
        public var warmth = 0.0
        public var skinShare = 1.0
        /// The light's raise to Skin's Highlights' target (`Offsets.skinTop`), luma.
        public var skinTop = 0.0
        /// Edits with Shadows on the frame's areas (`EditSettings.areaTone`, Dec 21): Shadows
        /// deepens the dark areas, all of it on the areas, as far as takes them to the target depth
        /// (`AreaTone.autoDarks`) times `areaDarks` (deepening against Auto 25–18, the Subject and
        /// people held 24–9; `docs/AUTO-PLAN.md`, Exposure). 0: Auto's Shadows fit, as before.
        public var areaDarks = 1.0
        /// Skin yellow of the band to the line by temperature and tint (`leastVisibleEdgeSolve`,
        /// Dec 20); false: temperature alone, as before, for comparing the two.
        public var yellowSkinTint = true
        /// How Contrast is set against Highlights and Shadows (`ContrastMode`).
        public var contrastMode = ContrastMode.fit
        public init(highlights: ToneFit, shadows: ToneFit, skinCap: Double, meter: MeterFit, vibrance: Double) {
            (self.highlights, self.shadows, self.skinCap, self.meter) = (highlights, shadows, skinCap, meter)
            self.vibrance = vibrance
        }

        /// These targets with the scene rules for `classes` (class → confidence) blended in:
        /// each offset shifts its line's intercept (the meter is linear in its intercept).
        public func adjusted(for classes: [SceneClass: Double], rules: [SceneClass: Offsets] = AutoTuning.sceneRules) -> Targets {
            let o = Offsets.blended(classes, rules: rules)
            var t = self
            t.meter.intercept += o.exposure
            t.highlights.intercept += o.highlights
            t.shadows.intercept += o.shadows
            t.vibrance += o.vibrance
            t.skinTop = o.skinTop
            t.warmth = o.warmth
            t.skinShare = clamp(1 - o.skinHeld, 0...1)
            return t
        }
    }

    /// A slider as a line in the subject's dark end (stops from mid-grey).
    public struct ToneFit: Sendable, Equatable {
        public var intercept: Double, slope: Double
        public init(intercept: Double, slope: Double) { (self.intercept, self.slope) = (intercept, slope) }
        func value(darkEnd: Double) -> Double { intercept + slope * darkEnd }
    }

    /// Exposure's correction, after undoing the camera's compensation: `intercept` plus `mean` ×
    /// the subject's mean and `brightEnd` × its bright end (stops from mid-grey, as if shot
    /// without compensation).
    public struct MeterFit: Sendable, Equatable {
        public var intercept: Double, mean: Double, brightEnd: Double
        public init(intercept: Double, mean: Double, brightEnd: Double) {
            (self.intercept, self.mean, self.brightEnd) = (intercept, mean, brightEnd)
        }
    }

    /// The photo's meter reading at the decode's exposure: Vision's subject (the centre without
    /// one) on a coarse grid of the linear light, in stops from mid-grey.
    public struct Meter: Sendable {
        /// The subject's mean (each cell's mean log luminance, held to `AutoTuning.meterRange`).
        public let mean: Double
        /// The subject's bright end: the 95th percentile of its cells' brightest pixels.
        public let brightEnd: Double
        /// The subject's dark end: the 5th percentile of its cells' mean log luminance (of the
        /// whole frame without a subject), unclamped.
        public let darkEnd: Double
        /// False: no subject found, the centre was metered.
        public let subject: Bool
        /// The camera's exposure compensation (EXIF), stops.
        public let compensation: Double

        /// The bright end with the compensation undone, and whether it's past the fitted range.
        var uncompensatedBrightEnd: Double { brightEnd - compensation }
        var isBrightEndHeld: Bool { uncompensatedBrightEnd > AutoTuning.meterBrightEndMax }

        /// Exposure Auto sets from this reading (before the skin cap). The bright end is held to
        /// the fitted range (`AutoTuning.meterBrightEndMax`).
        func exposure(_ t: Targets) -> Double {
            let c = compensation
            return -c + t.meter.intercept + t.meter.mean * (mean - c)
                + t.meter.brightEnd * min(uncompensatedBrightEnd, AutoTuning.meterBrightEndMax)
        }

        /// The linear light on the meter's grid (`AutoTuning.meterCells` on the long edge, row 0
        /// at the top): per cell, the mean and the maximum of log luminance in stops from 0.18.
        struct Grid {
            let width: Int, height: Int
            let means: [Double], tops: [Double]
            private let extent: CGRect, counts: [Double]

            init(_ light: CIImage) {
                extent = light.extent.integral
                let w = Int(extent.width), h = Int(extent.height)
                let k = Double(AutoTuning.meterCells) / Double(max(w, h))
                width = max(1, Int((Double(w) * k).rounded()))
                height = max(1, Int((Double(h) * k).rounded()))
                let rgba = EditRenderer.rgbaFloats(light, bounds: extent, colorSpace: EditRenderer.linearSRGB)
                var sum = [Double](repeating: 0, count: width * height), count = sum
                var top = [Double](repeating: -12, count: width * height)
                for y in 0..<h {
                    for x in 0..<w {
                        let i = (y * w + x) * 4
                        let lum = SRGB.luma(Double(rgba[i]), Double(rgba[i + 1]), Double(rgba[i + 2]))
                        let stops = log2(max(lum, 0.18 / 4096) / 0.18)
                        let c = Self.cell(x, y, w, h, width, height)
                        sum[c] += stops
                        count[c] += 1
                        top[c] = max(top[c], stops)
                    }
                }
                means = zip(sum, count).map { $0 / max($1, 1) }
                tops = top
                counts = count
            }

            private static func cell(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ gw: Int, _ gh: Int) -> Int {
                min(gh - 1, y * gh / h) * gw + min(gw - 1, x * gw / w)
            }

            /// `map` (a mask over the whole frame, any size, row 0 at the top as
            /// `EditRenderer.lumaImage` makes it) averaged per cell, fitted to the light's extent.
            func average(map: CIImage) -> [Double] { average(map.fitted(to: extent)) }

            /// `mask` (over the light's extent) averaged per cell; zeros without one.
            func average(_ mask: CIImage?) -> [Double] {
                var out = [Double](repeating: 0, count: width * height)
                guard let mask else { return out }
                let w = Int(extent.width), h = Int(extent.height)
                var m = [Float](repeating: 0, count: w * h)
                EditRenderer.context.render(mask, toBitmap: &m, rowBytes: w * 4, bounds: extent, format: .Rf, colorSpace: nil)
                for y in 0..<h { for x in 0..<w { out[Self.cell(x, y, w, h, width, height)] += Double(m[y * w + x]) } }
                return zip(out, counts).map { $0 / max($1, 1) }
            }
        }

        /// Reads `grid` (the linear light, as decoded) weighted by `subject` (per cell, 0…1, the
        /// subject mask's `Grid.average`; under half a cell in all: the centre), each cell's
        /// weight times `keep`'s where given (per cell, 0…1: the land meter's frame without the
        /// sky, `AutoSky`).
        static func read(_ grid: Grid, subject: [Double], keep: [Double]? = nil, compensation: Double) -> Meter {
            let t = AutoTuning.self
            let (gw, gh) = (grid.width, grid.height)
            let means = grid.means.map { min(max($0, t.meterRange.lowerBound), t.meterRange.upperBound) }
            // The frame metered: all of it, or what `keep` leaves. A subject (a bird) that's
            // nearly all outside it doesn't count, and the centre is metered instead.
            let frame = keep ?? [Double](repeating: 1, count: subject.count)
            var weights = zip(subject, frame).map { $0 * $1 }
            let found = weights.reduce(0, +) > 0.5
            if !found {
                let sigma = t.meterCentreSigma
                for y in 0..<gh {
                    for x in 0..<gw {
                        let dx = (Double(x) + 0.5) / Double(gw) - 0.5, dy = (Double(y) + 0.5) / Double(gh) - 0.5
                        weights[y * gw + x] = frame[y * gw + x] * exp(-0.5 * ((dx / sigma) * (dx / sigma) + (dy / sigma) * (dy / sigma)))
                    }
                }
            }
            // The centre all kept out (a frame whose land is all at the edges): the frame evenly.
            if weights.reduce(0, +) <= 0 { weights = frame }
            let total = max(weights.reduce(0, +), .leastNormalMagnitude)
            let mean = zip(means, weights).reduce(0) { $0 + $1.0 * $1.1 } / total
            let bright = weightedPercentile(grid.tops, weights, t.meterBrightEnd)
            // The dark end: the subject's, or the whole frame's (not the centre's) without one.
            let dark = weightedPercentile(grid.means, found ? weights : frame, 0.05)
            return Meter(mean: mean, brightEnd: bright, darkEnd: dark, subject: found, compensation: compensation)
        }
    }

    /// One trial's measurements: each face's skin, 95th percentile luma.
    public struct Stats: Sendable {
        public let skin: [Double]
        public var brightestSkin: Double? { skin.max() }
        /// The lightest skin less the darkest, 0 with one face.
        public var skinSpread: Double { (skin.max() ?? 0) - (skin.min() ?? 0) }
    }

    /// The faces' skin on the vectorscope (`Scopes.ycbcr` of the picture; degrees from +Cb, the
    /// skin-tone line at `Scopes.skinToneAngle`, yellow the larger angle), over every face's skin
    /// pixel of skin colour (`AutoTuning.skinHueLuma`, `skinHueAngles`), weighted by chroma.
    public struct SkinHue: Sendable {
        /// The edge toward yellow (95th percentile) and the bulk (median).
        public let edge: Double, median: Double
        /// The median chroma, ×100 (how much colour the skin has).
        public let chroma: Double
    }

    /// Auto for `settings` (its stock, crop, masks and everything Auto doesn't set are kept).
    /// Solved from scratch each time, on Neutral with nothing else applied (`docs/AUTO-PLAN.md`:
    /// stocks shouldn't need their own values); the values Auto sets are ignored as given.
    /// `faces` and `subject`: the editor's, if it has already found them (`EditMasks`), so the
    /// models don't run twice. (Auto's skin cap was fitted on the face models' skin on the face
    /// only; `EditMasks.faces` widens it to heads and necks, so pass faces measured as Auto does.)
    /// `progress` hears each stage as it starts ("Reading the light"), on Auto's thread.
    public static func solve(_ source: EditRenderer.Source, settings: EditSettings, faces: FaceParts? = nil,
                             subject: SubjectMask? = nil, targets: Targets = AutoTuning.targets,
                             progress: Progress? = nil) throws -> Result {
        let scene = try Scene(source, settings: settings, faces: faces, subject: subject, progress: progress)
        return scene.solve(targets: targets.adjusted(for: scene.classes), settings: settings, progress: progress)
    }

    /// Hears Auto's stages, for showing what it's doing.
    public typealias Progress = @Sendable (String) -> Void

    /// One photo prepared for solving: a small linear decode on Neutral with nothing applied,
    /// its analysis (for Highlights and Shadows' local part) and the face models' skin. Trials
    /// go through the real renderer (`EditRenderer.finish`), exposure by `approximate`.
    public final class Scene: @unchecked Sendable {
        /// Faces with fewer skin pixels than this at the trial size don't count.
        static let minSkinPixels = 12
        let source: EditRenderer.Source
        /// What was decoded: Neutral, as shot, the edit's base exposure and noise.
        let base: EditSettings
        /// At `EditAnalysis.longEdge`, held in memory (the RAW decode is lazy and the shared
        /// context caches nothing: without this every trial would decode the RAW again).
        let decoded: CIImage
        let analysis: EditAnalysis
        public let meter: Meter
        /// The meter's grid of the light and the subject's weight per cell, kept for metering
        /// again without the sky (`AutoSky`).
        let lightGrid: Meter.Grid
        let subjectWeights: [Double]
        let width: Int, height: Int
        /// Skin (0…1) at the trial size, row 0 at the top, the faces that count there, and each
        /// one's skin pixels (indices into the trial picture).
        let skin: [Float]
        let faces: [CGRect]
        let faceSkin: [[Int]]
        /// The light and content the photo was taken in, each class weighted by confidence
        /// (`SceneClassifier`); empty without the models.
        public let classes: [SceneClass: Double]

        /// What Auto decodes for `settings` of `source`: Neutral with nothing applied, as shot
        /// (Auto's white balance starts from the camera's), the lens's vignetting corrected
        /// (`EditSettings.measuring`), keeping the edit's base exposure and noise reduction.
        static func decodeSettings(for settings: EditSettings, on source: EditRenderer.Source) -> EditSettings {
            var b = EditSettings.measuring(source)
            b.baseExposure = settings.baseExposure
            b.noise = settings.noise
            return b
        }

        /// `faces` and `subject`: measured at `EditAnalysis.decodeLongEdge`, as `EditMasks` does;
        /// nil to measure.
        public convenience init(_ source: EditRenderer.Source, settings: EditSettings, faces: FaceParts? = nil,
                                subject: SubjectMask? = nil, progress: Progress? = nil) throws {
            let b = Self.decodeSettings(for: settings, on: source)
            try self.init(PhotoReading(source, baseExposure: b.baseExposure, noise: .some(b.noise)),
                          faces: faces, subject: subject, progress: progress)
        }

        /// From the reading's decode, analysis, faces and subject (`faces` and `subject` given
        /// instead, if not nil), measuring what it hasn't yet.
        public init(_ reading: PhotoReading, faces given: FaceParts? = nil, subject givenSubject: SubjectMask? = nil,
                    progress: Progress? = nil) throws {
            source = reading.source
            base = reading.settings
            progress?("Decoding the RAW")
            let full = try reading.decoded
            // The analysis (CPU), the face models and Vision's subject side by side.
            progress?(given == nil ? "Measuring tones, finding faces and the subject" : "Measuring tones and the subject")
            reading.prime([.analysis] + (given == nil ? [.faces] : []) + (givenSubject == nil ? [.subject] : []))
            let parts = given ?? reading.faces, subject = givenSubject ?? reading.subject
            analysis = try reading.analysis
            lightGrid = Meter.Grid(full)
            subjectWeights = lightGrid.average(subject?.subject)
            meter = Meter.read(lightGrid, subject: subjectWeights, compensation: source.exposureCompensation)
            let k = Self.trialScale(full)
            decoded = try reading.trial
            let e = decoded.extent.integral
            (width, height) = (Int(e.width), Int(e.height))
            var grid = [Float](repeating: 0, count: width * height)
            var boxes: [CGRect] = [], boxSkin: [[Int]] = []
            if let parts, let mask = parts.mask(.skin) {
                EditRenderer.context.render(mask.transformed(by: CGAffineTransform(scaleX: k, y: k)), toBitmap: &grid,
                                            rowBytes: width * 4, bounds: e, format: .Rf, colorSpace: nil)
                let m = AutoTuning.faceEdgeMargin
                for f in parts.faces {
                    let cx = f.bounds.midX / full.extent.width, cy = f.bounds.midY / full.extent.height
                    guard cx > m, cx < 1 - m, cy > m, cy < 1 - m else { continue }
                    // Face bounds are top-left origin, as the grid's rows are.
                    let box = CGRect(x: f.bounds.minX * k, y: f.bounds.minY * k, width: f.bounds.width * k, height: f.bounds.height * k)
                    let indices = Self.skinIndices(in: box, grid: grid, width: width, height: height)
                    if indices.count >= Self.minSkinPixels {
                        boxes.append(box)
                        boxSkin.append(indices)
                    }
                }
            }
            skin = grid
            faces = boxes
            faceSkin = boxSkin
            progress?("Reading the light")
            classes = reading.classes
        }

        /// `full` (the reading's decode) at the trial size, `EditAnalysis.longEdge`, held.
        static func trialDecode(_ full: CIImage) -> CIImage {
            held(full.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: trialScale(full), kCIInputAspectRatioKey: 1]))
        }
        /// The scale from `full` to the trial size.
        static func trialScale(_ full: CIImage) -> CGFloat { EditAnalysis.longEdge / max(full.extent.width, full.extent.height) }

        /// The trial picture of `decoded` (decoded with `base`) with `v` and nothing else.
        static func picture(_ decoded: CIImage, base: EditSettings, source: EditRenderer.Source,
                                    analysis: EditAnalysis, _ v: Values) -> CIImage {
            let s = v.applied(to: base)
            return EditRenderer.finish(EditRenderer.approximate(decoded, decodedWith: base, as: s, source: source),
                                       settings: s, analysis: analysis)
        }

        /// `image` rendered once and held as a bitmap (half floats, linear, as the working space).
        static func held(_ image: CIImage) -> CIImage {
            let e = image.extent.integral
            let w = Int(e.width), h = Int(e.height)
            var data = Data(count: w * h * 8)
            data.withUnsafeMutableBytes {
                EditRenderer.context.render(image, toBitmap: $0.baseAddress!, rowBytes: w * 8, bounds: e, format: .RGBAh,
                                            colorSpace: EditRenderer.linearSRGB)
            }
            return CIImage(bitmapData: data, bytesPerRow: w * 8, size: e.size, format: .RGBAh, colorSpace: EditRenderer.linearSRGB)
                .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
        }

        /// Grid indices of skin pixels in `box`.
        static func skinIndices(in box: CGRect, grid: [Float], width: Int, height: Int) -> [Int] {
            var out: [Int] = []
            // A face cut off at the edge reaches past the frame (`FaceParts.Face.bounds`).
            let x0 = max(0, Int(box.minX)), x1 = min(width, Int(box.maxX.rounded(.up)))
            let y0 = max(0, Int(box.minY)), y1 = min(height, Int(box.maxY.rounded(.up)))
            guard x0 < x1, y0 < y1 else { return [] }
            for y in y0..<y1 {
                for x in x0..<x1 where grid[y * width + x] > 0.5 {
                    out.append(y * width + x)
                }
            }
            return out
        }

        /// Luma (0–100) per 8-bit channel value: Rec.709 weights on the encoded values.
        private static let lumaTables: [[Float]] = [0.2126, 0.7152, 0.0722].map { w in
            (0..<256).map { Float(100 * w * Double($0) / 255) }
        }

        /// The picture with `v` (and nothing else), rendered at the trial size: sRGB, RGBA8. `base`:
        /// what it's rendered on (this scene's, Neutral, when nil).
        private func render(_ v: Values, base: EditSettings? = nil) -> [UInt8] {
            let picture = Self.picture(decoded, base: base ?? self.base, source: source, analysis: analysis, v)
            var px = [UInt8](repeating: 0, count: width * height * 4)
            EditRenderer.context.render(picture, toBitmap: &px, rowBytes: width * 4, bounds: decoded.extent.integral,
                                        format: .RGBA8, colorSpace: SRGB.space)
            return px
        }

        /// The mean CIE L*a*b* of the picture with `v` where `map` (a mask over the whole frame,
        /// any size, row 0 at the top as `EditRenderer.lumaImage` makes it) is over half; nil if
        /// nowhere.
        public func colour(_ v: Values, in map: CIImage) -> SIMD3<Double>? {
            let px = render(v)
            let e = decoded.extent.integral
            let fitted = map.fitted(to: e)
            var p = [Float](repeating: 0, count: width * height)
            EditRenderer.context.render(fitted, toBitmap: &p, rowBytes: width * 4, bounds: e, format: .Rf, colorSpace: nil)
            var sum = SIMD3<Double>(repeating: 0), n = 0
            for i in p.indices where p[i] > 0.5 {
                sum += SRGB.lab(Double(px[i * 4]) / 255, Double(px[i * 4 + 1]) / 255, Double(px[i * 4 + 2]) / 255)
                n += 1
            }
            return n > 0 ? sum / Double(n) : nil
        }

        /// Luma (0–100) of pixel `i` of `px`.
        static func luma(_ px: [UInt8], _ i: Int) -> Float {
            lumaTables[0][Int(px[i * 4])] + lumaTables[1][Int(px[i * 4 + 1])] + lumaTables[2][Int(px[i * 4 + 2])]
        }

        /// Luma (0–100) of every pixel of the picture with `v` (and nothing else) through `stock`
        /// (Neutral's when nil) at Intensity `amount`: for measuring how a stock moves the
        /// picture's ends (A7).
        func lumas(_ v: Values, stock: String? = nil, amount: Double = 1) -> [Float] {
            var b = base
            if let stock { (b.stock, b.stockAmount) = (stock, amount) }
            let px = render(v, base: b)
            return (0..<(width * height)).map { Self.luma(px, $0) }
        }

        /// The picture with `v` (and nothing else), measured.
        public func stats(_ v: Values) -> Stats {
            let px = render(v)
            return Stats(skin: faceSkin.map { Double(percentile($0.map { Self.luma(px, $0) }, 0.95)) })
        }

        /// The faces' skin on the vectorscope in the picture with `v`; nil without enough skin.
        /// `only`: those faces' skin alone (indices into `faces`).
        public func skinHue(_ v: Values, only: [Int]? = nil) -> SkinHue? {
            guard !faces.isEmpty else { return nil }
            let px = render(v)
            var angles: [Double] = [], chromas: [Double] = []
            let skin = only.map { $0.flatMap { faceSkin[$0] } } ?? Array(faceSkin.joined())
            for i in skin where AutoTuning.skinHueLuma.contains(Double(Self.luma(px, i))) {
                let c = Scopes.ycbcr(Double(px[i * 4]) / 255, Double(px[i * 4 + 1]) / 255, Double(px[i * 4 + 2]) / 255)
                let angle = atan2(c.cr, c.cb) * 180 / .pi
                guard AutoTuning.skinHueAngles.contains(angle) else { continue }
                angles.append(angle)
                chromas.append(hypot(c.cb, c.cr))
            }
            guard angles.count >= Self.minSkinPixels * 3 else { return nil }
            return SkinHue(edge: weightedPercentile(angles, chromas, 0.95), median: weightedPercentile(angles, chromas, 0.5),
                           chroma: 100 * Double(percentile(chromas.map(Float.init), 0.5)))
        }

        /// The exposure (within the cap) where `f`, increasing with exposure, reaches `target`:
        /// regula falsi with the Illinois step (a handful of trials; bisection took eleven).
        private func exposure(reaching target: Double, _ f: (Double) -> Double) -> Double {
            let cap = AutoTuning.exposureCap
            var (a, fa) = (-cap, f(-cap) - target)
            if fa >= 0 { return a }
            var (b, fb) = (cap, f(cap) - target)
            if fb <= 0 { return b }
            var side = 0
            for _ in 0..<8 {
                let c = (a * fb - b * fa) / (fb - fa)
                let fc = f(c) - target
                if abs(fc) < 0.5 { return c }
                if fc < 0 {
                    (a, fa) = (c, fc)
                    if side < 0 { fb /= 2 }
                    side = -1
                } else {
                    (b, fb) = (c, fc)
                    if side > 0 { fa /= 2 }
                    side = 1
                }
            }
            return (a * fb - b * fa) / (fb - fa)
        }

        /// `t`: with the scene rules for `classes` already in (`Targets.adjusted(for:)`).
        public func solve(targets t: Targets, settings: EditSettings, progress: Progress? = nil) -> Result {
            progress?("Metering exposure")
            var v = Values()
            v.vibrance = t.vibrance
            let cap = AutoTuning.exposureCap
            v.exposure = clamp(meter.exposure(t), -cap...cap)
            /// Highlights and Shadows from the subject's dark end at exposure `e` (the decode's
            /// light moves by exactly `e` stops).
            func tone(at e: Double) {
                v.highlights = clamp(t.highlights.value(darkEnd: meter.darkEnd + e), AutoTuning.highlightsRange)
                v.shadows = clamp(t.shadows.value(darkEnd: meter.darkEnd + e), AutoTuning.shadowsRange)
            }
            tone(at: v.exposure)
            var notes = [String(format: "exposure %+.2f: compensation %+.2f undone; %@ mean %+.2f, bright end %+.2f stops%@",
                                v.exposure, meter.compensation, meter.subject ? "subject" : "centre (no subject)",
                                meter.mean, meter.brightEnd, meter.isBrightEndHeld ? String(format: " (held to %+.1f)", AutoTuning.meterBrightEndMax) : "")]
            if !classes.isEmpty { notes.append("scene: " + SceneClassifier.describe(classes)) }
            progress?(faces.isEmpty ? "Balancing white for the light" : "Balancing white against the skin")
            notes.append(whiteBalance(&v, targets: t))
            func at(_ e: Double) -> Stats { var u = v; u.exposure = e; return stats(u) }
            let first = at(v.exposure)
            let skinCap = min(t.skinCap + AutoTuning.skinSpreadShare * first.skinSpread, max(t.skinCap, AutoTuning.skinCapMax))
            if !faces.isEmpty, let skin = first.brightestSkin, skin > skinCap {
                progress?("Holding the brightest skin under \(Int(skinCap.rounded()))")
                v.exposure = exposure(reaching: skinCap) { at($0).brightestSkin ?? 0 }
                notes.append(String(format: "lightest face's skin %.0f, capped at %.0f%@: exposure %+.2f", skin, skinCap,
                                    first.skin.count > 1 ? String(format: " (faces spread %.0f)", first.skinSpread) : "", v.exposure))
                tone(at: v.exposure)
            }
            notes.append(String(format: "highlights %+.2f, shadows %+.2f: %@ dark end %+.2f stops", v.highlights, v.shadows,
                                meter.subject ? "subject's" : "frame's", meter.darkEnd + v.exposure))
            if t.contrastMode == .pushRecover {
                notes.append(pushAndRecover(&v, settings: settings))
            }
            // On the areas last: the trials above (skin, white balance) are without it, as tested.
            // Shadows deepens as far as takes the dark areas to the target depth in the edit's picture.
            if t.contrastMode != .pushRecover, settings.areaTone, t.areaDarks > 0.001 {
                var edit = v.applied(to: settings)
                edit.shadows = 0
                let shift = (edit.baseExposure + edit.exposure) - (analysis.decodedWith.baseExposure + analysis.decodedWith.exposure)
                let darks = t.areaDarks * (EditRenderer.areaPicture(edit).map { AreaTone.autoDarks(analysis.areaLevels, shift: shift, picture: $0) } ?? 0)
                (v.shadows, v.shadowsArea) = (-darks, 1)
                notes.append(String(format: "shadows %+.2f, all on the areas: dark areas to %.1f stops under the middle", v.shadows, AreaTone.targetDepth))
            }
            if t.contrastMode == .stretch { notes.append(stretched(&v)) }
            let limited = v.limited(asShotTemperature: source.asShotTemperature, asShotTint: source.asShotTint)
            return Result(values: limited, notes: notes, edit: settings, scene: self, skinCap: skinCap, skinTop: t.skinTop)
        }

        /// The share of the trial picture with `v` (on the edit's stock, Intensity and area tone)
        /// crushed at each end (`AutoTuning.crushMargin` of the stock's black or white).
        func crushed(_ v: Values, settings: EditSettings, black: Float, white: Float) -> (black: Double, white: Double) {
            var b = base
            (b.stock, b.stockAmount, b.areaTone) = (settings.stock, settings.stockAmount, settings.areaTone)
            let px = render(v, base: b)
            var (k, w) = (0, 0)
            for i in 0..<(width * height) {
                let l = Self.luma(px, i)
                if l <= black { k += 1 } else if l >= white { w += 1 }
            }
            let n = Double(max(width * height, 1))
            return (Double(k) / n, Double(w) / n)
        }

        /// Recover, then stretch (`ContrastMode.stretch`): Contrast `AutoTuning.stretchShare` of the
        /// recovery (Highlights down plus Shadows up; on the areas Shadows deepens, so not counted).
        func stretched(_ v: inout Values) -> String {
            let recovery = max(-v.highlights, 0) + max(v.shadows, 0)
            let contrast = min(AutoTuning.stretchShare * recovery, AutoTuning.stretchCap)
            v.contrast = contrast
            return String(format: "stretch: contrast %+.2f for the recovery %.2f (highlights %+.2f, shadows %+.2f)",
                          contrast, recovery, v.highlights, v.shadows)
        }

        /// Push and recover (`ContrastMode.pushRecover`): Contrast until both ends start to crush, then
        /// Shadows and Highlights (within Auto's ranges) as little as brings each end back.
        func pushAndRecover(_ v: inout Values, settings: EditSettings) -> String {
            let t = AutoTuning.self
            (v.highlights, v.shadows, v.contrast, v.shadowsArea) = (0, 0, 0, nil)
            var b = base
            (b.stock, b.stockAmount, b.areaTone) = (settings.stock, settings.stockAmount, settings.areaTone)
            func lightestSkin(_ u: Values) -> Double? {
                guard !faceSkin.isEmpty else { return nil }
                let px = render(u, base: b)
                return faceSkin.map { Double(percentile($0.map { Self.luma(px, $0) }, 0.95)) }.max()
            }
            let skinBefore = lightestSkin(v)
            // The stock's own black and white as the edit calls it (luma 0–100 of a grey).
            var edit = v.applied(to: settings)
            edit.contrast = 0
            guard let picture = EditRenderer.areaPicture(edit) else { return "push and recover: no stock" }
            func lumaOf(_ shown: Double) -> Float {
                let lin = min(max(0.18 * pow(2, shown), 0), 1)
                return Float(100 * (lin <= 0.0031308 ? 12.92 * lin : 1.055 * pow(lin, 1 / 2.4) - 0.055))
            }
            func ends(_ c: Double) -> (Float, Float) {
                var p = picture
                p.contrast = c
                let out = AreaTone.outputCurve(p)
                return (lumaOf(out(AreaTone.lo - 2)) + Float(t.crushMargin), lumaOf(out(AreaTone.hi + 2)) - Float(t.crushMargin))
            }
            func crush(_ u: Values) -> (black: Double, white: Double) {
                let (k, w) = ends(u.contrast ?? 0)
                return crushed(u, settings: settings, black: k, white: w)
            }
            // The push: for each end the least Contrast that starts it crushing (bisection), the
            // first of the two, capped; fog holds it back.
            let cap = t.pushCap * (1 - min(max(classes[.fog] ?? 0, 0), 1))
            let before = crush(v)
            func reaching(_ end: KeyPath<(black: Double, white: Double), Double>) -> Double {
                let limit = before[keyPath: end] + t.pushShare
                func share(_ c: Double) -> Double { var u = v; u.contrast = c; return crush(u)[keyPath: end] }
                if share(cap) < limit { return cap }
                var (a, b) = (0.0, cap)
                for _ in 0..<6 { let m = (a + b) / 2; if share(m) >= limit { b = m } else { a = m } }
                return a
            }
            let (darkEnd, brightEnd) = (reaching(\.black), reaching(\.white))
            v.contrast = min(darkEnd, brightEnd)
            let pushed = crush(v)
            // The recovery: Shadows up until the black end is back, Highlights down until the white is.
            func least(_ range: ClosedRange<Double>, _ set: (inout Values, Double) -> Void,
                       _ end: KeyPath<(black: Double, white: Double), Double>, to target: Double) -> Double {
                func share(_ x: Double) -> Double { var u = v; set(&u, x); return crush(u)[keyPath: end] }
                let far = abs(range.lowerBound) > abs(range.upperBound) ? range.lowerBound : range.upperBound
                // Out of reach (a blown sky, a night's black): as little as gets near the most it
                // can (at the slider's end it greyed skies, DSCF3099).
                let target = max(target, share(far)) + AutoTuning.recoverSlack
                if share(0) <= target { return 0 }
                var (a, b) = (0.0, far)
                for _ in 0..<6 { let m = (a + b) / 2; if share(m) <= target { b = m } else { a = m } }
                return b
            }
            v.shadows = least(t.shadowsRange, { $0.shadows = $1 }, \.black, to: before.black)
            v.highlights = least(t.highlightsRange, { $0.highlights = $1 }, \.white, to: min(before.white, t.whiteShare))
            let after = crush(v)
            let skin = skinBefore.map { String(format: "; lightest skin %.1f → %.1f", $0, lightestSkin(v) ?? $0) } ?? ""
            return String(format: "push and recover: contrast %+.2f (dark end crushes at %+.2f, bright at %+.2f, cap %.2f), crushed black %.1f%% → %.1f%%, white %.1f%% → %.1f%%; shadows %+.2f, highlights %+.2f leave %.1f%% / %.1f%%",
                          v.contrast ?? 0, darkEnd, brightEnd, cap, 100 * before.black, 100 * pushed.black, 100 * before.white, 100 * pushed.white,
                          v.shadows, v.highlights, 100 * after.black, 100 * after.white) + skin
        }

        /// Where the skin's edge, falling in x (set into `v` by `set`) near `x0` where it's
        /// `edge`, reaches `target`: secant steps of `step` within `range`. The edge only falls
        /// near as shot (far out, skin leaves the red–yellow band), so the steps stop where it
        /// stops falling or can't be measured, and the trial nearest `target` (perhaps `x0`) wins.
        private func skinSolve(_ v: Values, from x0: Double, edge: Double, target: Double, step: Double,
                               within range: ClosedRange<Double>, _ set: (inout Values, Double) -> Void) -> Double {
            func f(_ x: Double) -> Double? { var u = v; set(&u, x); return skinHue(u)?.edge }
            var (x1, f1) = (x0, edge)
            var x2 = clamp(x0 + (edge > target ? step : -step), range)
            guard var f2 = f(x2) else { return x0 }
            var best = (x: x0, miss: abs(edge - target))
            func keep(_ x: Double, _ fx: Double) { if abs(fx - target) < best.miss { best = (x, abs(fx - target)) } }
            keep(x2, f2)
            for _ in 0..<6 {
                let slope = (f2 - f1) / (x2 - x1)
                guard slope < 0 else { break }
                let next = clamp(x2 + (target - f2) / slope, range)
                guard let fn = f(next) else { break }
                (x1, f1, x2, f2) = (x2, f2, next, fn)
                keep(x2, f2)
                if abs(f2 - target) < 0.5 || abs(x2 - x1) < 0.05 { break }
            }
            return best.x
        }

        /// White balance (A4) into `v`, from the camera's: the light's lean (`t.warmth`). Then the
        /// skin, the owner's way (`t.skinShare` of the way):
        /// - edge red of the band (`AutoTuning.skinHueDeadBand` around `AutoTuning.skinHueEdge`):
        ///   toward the line by at most `AutoTuning.skinEdgeMaxMove`, its chroma held (at least
        ///   the range's floor), temperature and tint solved together (`temperatureAndTintSolve`);
        /// - edge yellow of the band: temperature alone brings it to the line;
        /// - chroma outside `AutoTuning.skinChromaRange`: temperature alone brings it to the
        ///   range, then tint holds the edge inside the band;
        /// - otherwise, where the lean warms, tint holds the edge (`holdSkinWithTint`).
        private func whiteBalance(_ v: inout Values, targets t: Targets) -> String {
            let asShot = asShotMireds, shotTint = source.asShotTint
            var mireds = asShot - t.warmth
            var why = abs(t.warmth) < 0.5 ? "as shot" : String(format: "%+.0f mireds warmer (the light)", t.warmth)
            defer { if abs(mireds - asShot) >= 0.5 { v.temperature = source.kelvin(miredOffset: asShot - mireds) } }
            let u = with(v, mireds: mireds)
            guard t.skinShare > 0, let hue = skinHue(u) else { return note(mireds, why) }
            let line = AutoTuning.skinHueEdge, d = AutoTuning.skinHueDeadBand
            let band = (line - d)...(line + d), chroma = AutoTuning.skinChromaRange
            let start = (mireds: mireds, hue: hue)
            var solved: (mireds: Double, tint: Double)?
            var aim: String?
            if hue.edge < band.lowerBound {
                let edge = min(line, hue.edge + AutoTuning.skinEdgeMaxMove), c = max(hue.chroma, chroma.lowerBound)
                solved = temperatureAndTintSolve(u, from: start, targets: (edge, c))
                aim = String(format: "skin's edge %.0f° → %.0f°, chroma %.1f → %.1f", hue.edge, edge, hue.chroma, c)
            } else if hue.edge > band.upperBound {
                solved = t.yellowSkinTint ? leastVisibleEdgeSolve(u, from: start, target: line)
                    : temperatureSolve(u, from: start, target: line, cooler: true, \.edge).map { ($0.mireds, shotTint) }
                aim = String(format: "skin's edge %.0f° → %.0f°", hue.edge, line)
            } else if !chroma.contains(hue.chroma) {
                let c = clamp(hue.chroma, chroma)
                if let s = temperatureSolve(u, from: start, target: c, cooler: hue.chroma > c, \.chroma) {
                    solved = (s.mireds, shotTint)
                    if !band.contains(s.hue.edge) {
                        solved = temperatureAndTintSolve(with(u, mireds: s.mireds), from: s, targets: (clamp(s.hue.edge, band), c)) ?? solved
                    }
                }
                aim = String(format: "skin's chroma %.1f → %.1f", hue.chroma, c)
            }
            if let aim, let solved {
                mireds += t.skinShare * (solved.mireds - mireds)
                let tint = shotTint + Self.skinGreen(t.skinShare * (solved.tint - shotTint))
                if abs(tint - shotTint) >= 0.5 { v.tint = tint }
                why += String(format: "; %@: tint %+.0f%@", aim, tint - shotTint,
                              t.skinShare < 1 ? String(format: ", %.0f%% of the way (the light)", 100 * t.skinShare) : "")
            } else if let aim {
                why += "; \(aim): no move found"
            } else if t.warmth > 0.5, let held = holdSkinWithTint(u, edge: hue.edge, shotEdge: skinHue(v)?.edge) {
                let tint = shotTint + Self.skinGreen(held.tint - shotTint)
                if abs(tint - shotTint) >= 0.5 { v.tint = tint }
                why += String(format: "; tint %+.0f holds the skin's edge toward %.0f°", tint - shotTint, held.edge)
            }
            return note(mireds, why)
        }

        private var asShotMireds: Double { 1e6 / source.asShotTemperature }

        /// A skin rule's tint shift (from as shot): toward green, `AutoTuning.skinGreenShare` of
        /// it and at most `AutoTuning.skinGreenCap`; toward magenta as it is.
        static func skinGreen(_ shift: Double) -> Double {
            shift < 0 ? max(AutoTuning.skinGreenShare * shift, -AutoTuning.skinGreenCap) : shift
        }

        /// `v` at `m` mireds (the solvers' unit: more is cooler).
        private func with(_ v: Values, mireds m: Double) -> Values {
            var u = v
            u.temperature = source.kelvin(miredOffset: asShotMireds - m)
            return u
        }

        /// Temperature alone (tint as `v` has it) where `metric` of the skin reaches `target`,
        /// searching only `cooler` or warmer than `start` (its mireds and the skin measured there):
        /// secant steps, each held to ±25 mireds and the whole within the cap; the trial nearest
        /// wins, with the skin measured there. Nil when nothing moves.
        private func temperatureSolve(_ v: Values, from start: (mireds: Double, hue: SkinHue), target: Double, cooler: Bool,
                                      _ metric: (SkinHue) -> Double) -> (mireds: Double, hue: SkinHue)? {
            let m0 = start.mireds, cap = AutoTuning.temperatureCapMireds
            let allowed = cooler ? m0...(asShotMireds + cap) : (asShotMireds - cap)...m0
            func f(_ m: Double) -> (miss: Double, hue: SkinHue)? { skinHue(with(v, mireds: m)).map { (metric($0) - target, $0) } }
            var (x1, f1) = (m0, metric(start.hue) - target)
            var x2 = clamp(m0 + (cooler ? 5 : -5), allowed)
            guard x2 != x1, let t2 = f(x2) else { return nil }
            var f2 = t2.miss
            var best = abs(f1) <= abs(f2) ? (x: x1, miss: abs(f1), hue: start.hue) : (x: x2, miss: abs(f2), hue: t2.hue)
            for _ in 0..<6 {
                guard abs(f2 - f1) > 1e-6, best.miss > 0.25 else { break }
                let next = clamp(clamp(x2 - f2 * (x2 - x1) / (f2 - f1), (x2 - 25)...(x2 + 25)), allowed)
                guard next != x2, let tn = f(next) else { break }
                (x1, f1, x2, f2) = (x2, f2, next, tn.miss)
                if abs(tn.miss) < best.miss { best = (next, abs(tn.miss), tn.hue) }
            }
            return abs(best.x - m0) < 0.5 ? nil : (best.x, best.hue)
        }

        /// Temperature and tint (from `start`'s mireds, its skin measured there, and tint as shot)
        /// that bring the skin's edge and chroma to `targets`: Newton steps on a finite-difference
        /// Jacobian, each step held to ±25 mireds and ±12 tint and the whole within Auto's caps.
        /// The trial nearest the targets wins (edge in degrees, chroma ×2); nil when nothing moves.
        private func temperatureAndTintSolve(_ v: Values, from start: (mireds: Double, hue: SkinHue),
                                             targets: (edge: Double, chroma: Double)) -> (mireds: Double, tint: Double)? {
            let asShot = asShotMireds, shotTint = source.asShotTint
            let (mCap, tCap) = (AutoTuning.temperatureCapMireds, AutoTuning.tintCap)
            func residual(_ h: SkinHue) -> SIMD2<Double> { SIMD2(h.edge - targets.edge, h.chroma - targets.chroma) }
            func f(_ x: SIMD2<Double>) -> SIMD2<Double>? {
                var u = with(v, mireds: x.x)
                u.tint = x.y
                return skinHue(u).map(residual)
            }
            func miss(_ r: SIMD2<Double>) -> Double { abs(r.x) + 2 * abs(r.y) }
            let x0 = SIMD2(start.mireds, shotTint)
            var (x, fx) = (x0, residual(start.hue))
            var best = (x: x, miss: miss(fx))
            let (dm, dt) = (-5.0, -3.0)
            for _ in 0..<5 {
                if abs(fx.x) < 0.5, abs(fx.y) < 0.25 { break }
                guard let fm = f(x + SIMD2(dm, 0)), let ft = f(x + SIMD2(0, dt)) else { break }
                let (a, c) = ((fm.x - fx.x) / dm, (fm.y - fx.y) / dm)
                let (b, d) = ((ft.x - fx.x) / dt, (ft.y - fx.y) / dt)
                let det = a * d - b * c
                guard abs(det) > 1e-9 else { break }
                var step = SIMD2((-fx.x * d + fx.y * b) / det, (fx.x * c - fx.y * a) / det)
                step = SIMD2(clamp(step.x, -25...25), clamp(step.y, -12...12))
                let moved = SIMD2(clamp(x.x + step.x, (asShot - mCap)...(asShot + mCap)), clamp(x.y + step.y, (shotTint - tCap)...(shotTint + tCap)))
                guard moved != x, let next = f(moved) else { break }
                (x, fx) = (moved, next)
                if miss(fx) < best.miss { best = (x, miss(fx)) }
            }
            return best.x == x0 ? nil : (best.x.x, best.x.y)
        }

        /// Temperature and tint (from `start`'s mireds, its skin measured there, and tint as shot)
        /// that bring the skin's edge to `target` by the least visible move: the edge is one
        /// constraint, and each step goes along it weighted by how visible each slider is
        /// (`AutoTuning.visibleMireds` and `visibleTint` look alike). Only cooler and more magenta
        /// (it's for skin yellow of the line); steps held to ±25 mireds and ±12 tint, the whole
        /// within Auto's caps; the trial nearest wins; nil when nothing moves.
        private func leastVisibleEdgeSolve(_ v: Values, from start: (mireds: Double, hue: SkinHue),
                                           target: Double) -> (mireds: Double, tint: Double)? {
            let asShot = asShotMireds, shotTint = source.asShotTint
            let (mCap, tCap) = (AutoTuning.temperatureCapMireds, AutoTuning.tintCap)
            let (wm, wt) = (AutoTuning.visibleMireds * AutoTuning.visibleMireds, AutoTuning.visibleTint * AutoTuning.visibleTint)
            func f(_ x: SIMD2<Double>) -> Double? {
                var u = with(v, mireds: x.x)
                u.tint = x.y
                return skinHue(u).map { $0.edge - target }
            }
            let x0 = SIMD2(start.mireds, shotTint)
            var (x, fx) = (x0, start.hue.edge - target)
            var best = (x: x, miss: abs(fx))
            let (dm, dt) = (-5.0, 3.0)
            for _ in 0..<5 {
                if abs(fx) < 0.5 { break }
                guard let fm = f(x + SIMD2(dm, 0)), let ft = f(x + SIMD2(0, dt)) else { break }
                let g = SIMD2((fm - fx) / dm, (ft - fx) / dt)
                let norm = wm * g.x * g.x + wt * g.y * g.y
                guard norm > 1e-9 else { break }
                var step = -fx / norm * SIMD2(wm * g.x, wt * g.y)
                step = SIMD2(clamp(step.x, -25...25), clamp(step.y, -12...12))
                // Yellow skin only ever goes cooler and more magenta: far off, the edge stops
                // following the sliders and the step would run the other way (DSCF3339).
                let moved = SIMD2(clamp(x.x + step.x, x0.x...max(x0.x, asShot + mCap)), clamp(x.y + step.y, shotTint...(shotTint + min(tCap, AutoTuning.skinMagentaCap))))
                guard moved != x, let next = f(moved) else { break }
                (x, fx) = (moved, next)
                if abs(fx) < best.miss { best = (x, abs(fx)) }
            }
            return best.x == x0 ? nil : (best.x.x, best.x.y)
        }

        /// The owner's way: warmth for life in the skin, tint to keep it on the line. The warming
        /// (`v`, skin's edge `edge`; `shotEdge` before it) may bring the edge to the line, not past
        /// it; tint takes back the rest. Nil when no tint is needed.
        private func holdSkinWithTint(_ v: Values, edge: Double, shotEdge: Double?) -> (tint: Double, edge: Double)? {
            guard let before = shotEdge else { return nil }
            let line = AutoTuning.skinHueEdge
            let target = clamp(edge, min(before, line)...max(before, line))
            guard abs(edge - target) > 0.5 else { return nil }
            let (shot, cap) = (source.asShotTint, AutoTuning.tintCap)
            // Magenta (more tint) moves skin toward red: the edge falls as tint rises.
            let tint = skinSolve(v, from: shot, edge: edge, target: target, step: 3, within: (shot - cap)...(shot + cap)) { $0.tint = $1 }
            return abs(tint - shot) >= 0.5 ? (tint, target) : nil
        }

        private func note(_ mireds: Double, _ why: String) -> String {
            String(format: "white balance %.0f K (as shot %.0f K): %@", 1e6 / mireds, source.asShotTemperature, why)
        }
    }
}

extension CIImage {
    /// This map (a mask over the whole frame, any size and origin) stretched over `extent`.
    func fitted(to extent: CGRect) -> CIImage {
        let sx = extent.width / self.extent.width, sy = extent.height / self.extent.height
        return transformed(by: CGAffineTransform(translationX: -self.extent.minX, y: -self.extent.minY))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
    }
}
