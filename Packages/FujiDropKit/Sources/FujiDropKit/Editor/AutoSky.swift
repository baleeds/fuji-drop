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
///
/// Off (`enabled`) until checked against the owner's edits on the sheet: `minGap` and
/// `leftWhite` come from 22 of their Neutral landscape edits (9 with a sky gap over 3 stops).
public enum AutoSkyTuning {
    /// What the editor does: no sky pull yet.
    public static let enabled = false
    /// The land needs at least this much of the frame for the sky–land gap to be read.
    public static let minLand = 0.25
    /// The sky's meter over the land's, in stops, from which the sky is pulled. The owner's
    /// edits: every pull of −0.85 or more is at a gap of 3.0 or over; under 3.0, none past −0.28.
    public static let minGap = 3.0
    /// Pure white on the waveform (0–100).
    public static let whiteLuma = 97.0
    /// The share of the recoverable white left at or over `whiteLuma` once pulled.
    public static let leftWhite = 0.1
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
    /// over the recipe's; as it is where there's no sky to pull (not a landscape, snow, a gap
    /// under `minGap`, or too little white that can come back).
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
        let all = scene.pixels(in: .sky, masks: masks)
        guard !all.isEmpty else { return self }
        // Sky Exposure from the recipe's (u = 0) to the floor (u = 1).
        let set = { (e: inout EditSettings, u: Double) in e[.sky].exposure = recipe + (t.skyExposureFloor - recipe) * u }
        var floor = edit
        set(&floor, 1)
        let white = Float(t.whiteLuma)
        let now = scene.regionLumas(values, edit: edit, masks: masks, at: all)
        let pulled = scene.regionLumas(values, edit: floor, masks: masks, at: all)
        let recoverable = all.indices.filter { now[$0] >= white && pulled[$0] < white }
        let stuck = all.indices.filter { pulled[$0] >= white }.count
        let share = Double(recoverable.count) / Double(all.count)
        guard share >= t.minRecoverable, recoverable.count >= AutoHighlightTuning.minPixels else {
            result.notes.append(String(format: "sky %.1f stops over the land, %.0f%% white that can come back (%.0f%% stuck): left to the recipe",
                                       reading.gap, share * 100, Double(stuck) / Double(all.count) * 100))
            return result
        }
        // Nearly all the recoverable white under white: their (1 − leftWhite) percentile just under it.
        let p = 1 - t.leftWhite
        guard let solved = strength(t.whiteLuma - 1, recoverable.map { all[$0] }, percentile: p,
                                    start: Double(percentile(recoverable.map { now[$0] }, p)),
                                    full: Double(percentile(recoverable.map { pulled[$0] }, p)),
                                    edit: edit, masks: masks, set) else { return result }
        set(&result.edit, solved.strength)
        result.notes.append(String(format: "sky %.1f stops over the land, %.0f%% white that can come back (%.0f%% stuck): exposure %+.2f (recipe %+.2f)%@",
                                   reading.gap, share * 100, Double(stuck) / Double(all.count) * 100,
                                   result.edit[.sky].exposure, recipe, solved.strength >= 1 ? ", at the floor" : ""))
        return result
    }
}
