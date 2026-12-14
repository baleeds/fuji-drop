import CoreImage
import Foundation

/// Auto pulls a white sky back (`docs/AUTO-PLAN.md`, "Sky pulled until its detail is back"),
/// in the region stage, once the masks are found, as the owner does by eye: Sky Exposure down
/// until the waveform shows nearly all the detail back from pure white.
///
/// - **When**: in a landscape whose sky meters at least `minGap` stops over its land (the
///   edges of the day; in broad daylight the two sit close and the recipe is left alone).
/// - **How far**: the sky's white pixels (luma ≥ `whiteLuma` in Auto's picture) that come back
///   at `skyExposureFloor` are what can be recovered; the rest are stuck. Sky Exposure is
///   solved so that all but `leftWhite` of the recoverable ones are under white. Nothing, or
///   too little, to recover: the recipe is left alone.
/// - **Never under the horizon**: along the horizon (`AutoSky.horizon`), the sky's median is
///   kept `overLand` over the land's bright end (`horizonLandPercentile`), so a sky over bright
///   land against it (hazy distant ridges, a sunlit snowfield) isn't pulled darker than what's
///   under it; a sky already there isn't pulled. (The red car at sunset, DSCF3621: the haze
///   over the far ridges is land, nearly as bright as the sky.)
///
/// On since the owner checked the sheet (Dec 8). `minGap` and `leftWhite` come from 22 of
/// their Neutral landscape edits (9 with a sky gap over 3 stops).
public enum AutoSkyTuning {
    /// Whether the editor pulls the sky (on Dec 8, after the owner checked the sheet).
    public static let enabled = true
    /// The land needs at least this much of the frame for the sky–land gap to be read.
    public static let minLand = 0.25
    /// The sky's meter over the land's, in stops, from which the sky is pulled. The owner's
    /// edits: every pull of −0.85 or more is at a gap of 3.0 or over; under 3.0, none past −0.28.
    public static let minGap = 3.0
    /// Pure white on the waveform (0–100).
    public static let whiteLuma = 97.0
    /// The share of the recoverable white left at or over `whiteLuma` once pulled.
    public static let leftWhite = 0.1
    /// How far (luma) the sky's median along the horizon stays over the land's bright end there
    /// (its `horizonLandPercentile`).
    public static let overLand = 5.0
    public static let horizonLandPercentile = 0.75
    /// How far from the horizon its bands reach, as a share of the trial picture's long edge;
    /// `horizonWidening` times as far when that finds no horizon (a Sky mask's soft edge wider
    /// than the band). With none even so, the sky isn't pulled: unguarded, it can drop under
    /// bright land (DSCF3621's haze).
    public static let horizonBand = 0.03, horizonWidening = 3.0
    /// Recoverable white under this share of the sky: nothing worth pulling for.
    public static let minRecoverable = 0.02
    /// The furthest Auto pulls Sky Exposure. The owner's pulls: −0.85 to −1.15. Past about −1.5
    /// the mask's edge shows along ridgelines (the glacier: a pink rim on the right-hand mountain).
    public static let skyExposureFloor = -1.25
}

public enum AutoSky {
    /// The photo's light read apart: the land (the meter without the sky's cells) and the
    /// sky (the meter on the sky's cells alone), in stops from mid-grey at the decode's
    /// exposure, as `AutoAdjust.Meter` reads them.
    public struct Reading: Sendable {
        /// The sky's share of the frame (its mask over the meter's grid).
        public let sky: Double
        /// The meter as Auto reads it today (subject, or the centre), and without the sky.
        public let whole: AutoAdjust.Meter
        public let land: AutoAdjust.Meter
        /// The sky's cells alone.
        public let skyMeter: AutoAdjust.Meter

        /// How many stops the sky meters over the land.
        public var gap: Double { skyMeter.mean - land.mean }
    }

    /// The sky along the horizon (`pixels`, its median at the recipe and at the floor) and the
    /// land's bright end below it, in luma.
    struct Horizon {
        let pixels: [Int]
        let skyMedian: Double, floorMedian: Double, landTop: Double
        /// The lowest the sky's median there goes: `overLand` over the land.
        var lowest: Double { landTop + AutoSkyTuning.overLand }
    }

    /// The sky and the land along the horizon in `mask` (the Sky mask, `width` × `height`, row by
    /// row): sky pixels (over 0.5) within `radius` (`AutoSkyTuning.horizonBand` of the long edge
    /// when nil) of land (under 0.1), and land pixels within it of sky. The mask's soft edge
    /// between is in neither.
    static func horizon(_ mask: [Float], width: Int, height: Int, radius: Int? = nil) -> (sky: [Int], land: [Int]) {
        let r = radius ?? max(1, Int(Double(max(width, height)) * AutoSkyTuning.horizonBand))
        let sky = mask.map { $0 > 0.5 ? Float(1) : 0 }, land = mask.map { $0 < 0.1 ? Float(1) : 0 }
        let nearSky = EditAnalysis.dilate(sky, width: width, height: height, radius: r)
        let nearLand = EditAnalysis.dilate(land, width: width, height: height, radius: r)
        return (mask.indices.filter { sky[$0] > 0 && nearLand[$0] > 0 }, mask.indices.filter { land[$0] > 0 && nearSky[$0] > 0 })
    }
}

extension AutoAdjust.Scene {
    /// The light read apart by `skyMap` (`EditMasks.scene`'s Sky map); nil when the sky or the
    /// land is too small to read (under a cell of sky, `AutoSkyTuning.minLand`).
    public func skyReading(_ skyMap: CIImage) -> AutoSky.Reading? {
        let sky = lightGrid.average(map: skyMap)
        let cells = sky.reduce(0, +), share = cells / Double(sky.count)
        guard cells >= 1, 1 - share >= AutoSkyTuning.minLand else { return nil }
        let c = source.exposureCompensation
        return AutoSky.Reading(sky: share, whole: meter,
                               land: AutoAdjust.Meter.read(lightGrid, subject: subjectWeights, keep: sky.map { 1 - $0 }, compensation: c),
                               skyMeter: AutoAdjust.Meter.read(lightGrid, subject: sky, compensation: c))
    }
}

extension AutoAdjust.Result {
    /// With Sky Exposure pulled until nearly all the sky's recoverable white is back (`AutoSky`),
    /// over the recipe's, and no further than keeps the sky over the land's bright end; as it is
    /// where there's no sky to pull (not a landscape, snow, a gap under `minGap`, too little
    /// white that can come back, or a sky already no brighter than the land).
    func withSkyPull(_ masks: EditMasks, found: AutoAdjust.Found, progress: AutoAdjust.Progress? = nil) -> AutoAdjust.Result {
        let t = AutoSkyTuning.self
        guard let scene, found.isLandscape, found.snow <= AutoRegionTuning.skySnowFloor, let map = masks.scene?.maps[.sky],
              let reading = scene.skyReading(map) else { return self }
        var result = self
        guard reading.gap >= t.minGap else {
            result.notes.append(String(format: "sky %.1f stops over the land: left to the recipe", reading.gap))
            return result
        }
        let recipe = edit[.sky].exposure
        guard recipe > t.skyExposureFloor else { return self }
        progress?("Bringing the sky's detail back")
        let mask = scene.mask(.sky, masks: masks)
        let all = mask.indices.filter { mask[$0] > 0.5 }
        guard !all.isEmpty else { return self }
        // Sky Exposure from the recipe's (u = 0) to the floor (u = 1).
        let set = { (e: inout EditSettings, u: Double) in e[.sky].exposure = recipe + (t.skyExposureFloor - recipe) * u }
        var floor = edit
        set(&floor, 1)
        // White now that comes back under `target` at the floor: what the solve brings under it.
        let white = Float(t.whiteLuma), target = t.whiteLuma - 1
        let now = scene.regionLumas(values, edit: edit, masks: masks, at: all)
        let pulled = scene.regionLumas(values, edit: floor, masks: masks, at: all)
        let recoverable = all.indices.filter { now[$0] >= white && pulled[$0] < Float(target) }
        let stuck = all.indices.filter { pulled[$0] >= white }.count
        let share = Double(recoverable.count) / Double(all.count)
        let about = String(format: "sky %.1f stops over the land, %.0f%% white that can come back (%.0f%% stuck)",
                           reading.gap, share * 100, Double(stuck) / Double(all.count) * 100)
        guard share >= t.minRecoverable, recoverable.count >= AutoHighlightTuning.minPixels else {
            result.notes.append(about + ": left to the recipe")
            return result
        }
        guard let horizon = self.horizon(mask, sky: all, now: now, pulled: pulled, masks: masks) else {
            result.notes.append(about + ": no horizon along the sky's edge, left to the recipe")
            return result
        }
        if horizon.skyMedian <= horizon.lowest + 0.5 {
            result.notes.append(String(format: "sky %.1f stops over the land, %.0f at the horizon over land at %.0f: not pulled under the land",
                                       reading.gap, horizon.skyMedian, horizon.landTop))
            return result
        }
        // Nearly all the recoverable white under white: their (1 − leftWhite) percentile at `target`.
        let p = 1 - t.leftWhite
        guard let solved = strength(target, recoverable.map { all[$0] }, percentile: p,
                                    start: Double(percentile(recoverable.map { now[$0] }, p)),
                                    full: Double(percentile(recoverable.map { pulled[$0] }, p)),
                                    edit: edit, masks: masks, set) else { return result }
        let limit = self.limit(solved.strength, at: horizon, masks: masks, set)
        set(&result.edit, limit)
        var how = ""
        if limit < solved.strength {
            how = String(format: ", held at %.0f at the horizon over land at %.0f", horizon.lowest, horizon.landTop)
        } else if solved.strength >= 1 {
            how = ", at the floor"
        }
        result.notes.append(about + String(format: ": exposure %+.2f (recipe %+.2f)", result.edit[.sky].exposure, recipe) + how)
        return result
    }

    /// The sky and the land's bright end (`horizonLandPercentile`) along the horizon, in the
    /// recipe's picture, the band widened once (`horizonWidening`) if it finds too little; nil
    /// without enough of both even so. `sky`, `now`, `pulled`: the sky's pixels and
    /// their lumas at the recipe and at the floor.
    private func horizon(_ mask: [Float], sky: [Int], now: [Float], pulled: [Float], masks: EditMasks) -> AutoSky.Horizon? {
        guard let scene else { return nil }
        let r = max(1, Int(Double(max(scene.width, scene.height)) * AutoSkyTuning.horizonBand))
        for radius in [r, Int(Double(r) * AutoSkyTuning.horizonWidening)] {
            let band = AutoSky.horizon(mask, width: scene.width, height: scene.height, radius: radius)
            var inBand = [Bool](repeating: false, count: mask.count)
            for i in band.sky { inBand[i] = true }
            let near = sky.indices.filter { inBand[sky[$0]] }
            guard near.count >= AutoHighlightTuning.minPixels, !band.land.isEmpty else { continue }
            let land = scene.regionLumas(values, edit: edit, masks: masks, at: band.land)
            return AutoSky.Horizon(pixels: near.map { sky[$0] }, skyMedian: Double(percentile(near.map { now[$0] }, 0.5)),
                                   floorMedian: Double(percentile(near.map { pulled[$0] }, 0.5)),
                                   landTop: Double(percentile(land, AutoSkyTuning.horizonLandPercentile)))
        }
        return nil
    }

    /// `u`, or the strength under it that keeps the sky's median along the horizon at
    /// `horizon.lowest`: solved only when `u` takes it under.
    private func limit(_ u: Double, at horizon: AutoSky.Horizon, masks: EditMasks,
                       _ set: @escaping (inout EditSettings, Double) -> Void) -> Double {
        var e = edit
        set(&e, u)
        guard let scene, scene.luma(values, edit: e, masks: masks, at: horizon.pixels, percentile: 0.5) < horizon.lowest else { return u }
        return strength(horizon.lowest, horizon.pixels, percentile: 0.5, start: horizon.skyMedian, full: horizon.floorMedian,
                        edit: edit, masks: masks, set).map { min($0.strength, u) } ?? 0
    }
}
