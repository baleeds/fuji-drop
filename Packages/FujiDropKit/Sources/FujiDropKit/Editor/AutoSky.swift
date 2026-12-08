import CoreImage
import Foundation

/// Auto's sky and land metered apart (`docs/AUTO-PLAN.md`, "Sky and land metered apart"), in
/// the region stage, once the masks are found:
///
/// - **Land meter**: in a landscape (sky over `AutoRegionTuning.skyCoverage`, no portrait faces),
///   the meter is read again without the sky's cells and Auto solved again from that reading,
///   so a bright sky doesn't pull the land down (the glacier, DSCF0547: −1.53 EV from a centre
///   that was a third sky).
/// - **Sky target**: the Sky mask's Exposure is solved so the sky's luma at `skyPercentile`, in
///   Auto's picture, reaches the light's target (`target(for:)`). Pixels still white with the
///   sky at `skyExposureFloor` (every channel clipped: nothing to bring back) are left out, so
///   a sun-blown patch doesn't drag the rest of the sky down chasing it. Auto only pulls down.
///
/// Both are off (`options`) until the owner's landscape edits set the targets: the land
/// meter's correction was fitted on centre and subject readings, and the sky's target is a
/// stand-in. `AutoSkyDataTests` dumps what's needed to set both.
public enum AutoSkyTuning {
    /// What Auto does today: neither.
    public static let options = AutoSky.Options()
    /// The land meter needs at least this much of the frame left without the sky.
    public static let minLand = 0.25
    /// The sky's luma (0–100, as the waveform shows it) is measured at this percentile.
    public static let skyPercentile = 0.5
    /// The sky's target luma at `skyPercentile`. A stand-in (not fitted): about where the
    /// glacier's sky sat with the land lifted half a stop and the sky a stop under Auto.
    public static let skyTarget = 72.0
    /// Per light (`SceneClass.lights`), added to `skyTarget` by the classifier's confidence.
    /// Empty until the owner's landscape edits say what each light asks for.
    public static let skyTargetOffsets: [AutoAdjust.SceneClass: Double] = [:]
    /// The furthest Auto pulls the Sky mask's Exposure: past about −1 the mask's edge shows
    /// along ridgelines (the glacier at −1.5: a pink rim on the right-hand mountain).
    public static let skyExposureFloor = -1.0
    /// A sky pixel at or over this luma with the sky at `skyExposureFloor` can't come back.
    public static let stuckLuma = 97.0
    /// A sky with less than this share left once its stuck pixels are out is left alone.
    public static let minRecoverable = 0.2
}

public enum AutoSky {
    /// Which parts run (`AutoSkyTuning.options` for the editor; tests turn them on).
    public struct Options: Sendable, Equatable {
        public var landMeter = false
        public var skyTarget = false
        public init(landMeter: Bool = false, skyTarget: Bool = false) {
            (self.landMeter, self.skyTarget) = (landMeter, skyTarget)
        }
        public static let all = Options(landMeter: true, skyTarget: true)
    }

    /// The sky's target luma for `classes` (class → confidence).
    public static func target(for classes: [AutoAdjust.SceneClass: Double]) -> Double {
        classes.reduce(AutoSkyTuning.skyTarget) { $0 + $1.value * (AutoSkyTuning.skyTargetOffsets[$1.key] ?? 0) }
    }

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
    /// Auto solved again from the land meter (`AutoSky`) where `found` is a landscape; nil
    /// where it isn't, or the sky or land is too small to read.
    func landMetered(_ masks: EditMasks, found: AutoAdjust.Found, progress: AutoAdjust.Progress? = nil) -> AutoAdjust.Result? {
        guard let scene, let targets, found.isLandscape, let map = masks.scene?.maps[.sky],
              let reading = scene.skyReading(map) else { return nil }
        progress?("Metering the land without the sky")
        var solved = scene.solve(targets: targets, settings: edit, meter: reading.land)
        solved.notes.append(String(format: "land metered without the sky (%.0f%%): mean %+.2f, bright end %+.2f stops; exposure %+.2f → %+.2f",
                                   reading.sky * 100, reading.land.mean, reading.land.brightEnd, values.exposure, solved.values.exposure))
        return solved
    }

    /// With the Sky mask's Exposure solved toward the light's target (`AutoSky`), over the
    /// recipe's; as it is where there's no sky to pull (not a landscape, snow, too little of
    /// it can come back, or already at or under the target).
    func withSkyTarget(_ masks: EditMasks, found: AutoAdjust.Found, progress: AutoAdjust.Progress? = nil) -> AutoAdjust.Result {
        let t = AutoSkyTuning.self
        guard let scene, found.isLandscape, found.snow <= AutoRegionTuning.skySnowFloor else { return self }
        progress?("Metering the sky")
        let all = scene.pixels(in: .sky, masks: masks)
        guard !all.isEmpty else { return self }
        var result = self
        // What can come back: the sky's pixels not still white at the floor.
        var floor = edit
        floor[.sky].exposure = t.skyExposureFloor
        let kept = zip(all, scene.regionLumas(values, edit: floor, masks: masks, at: all)).filter { Double($0.1) < t.stuckLuma }
        let share = Double(kept.count) / Double(all.count)
        guard share >= t.minRecoverable else {
            result.notes.append(String(format: "sky: %.0f%% can't come back; left to the recipe", (1 - share) * 100))
            return result
        }
        guard kept.count >= AutoHighlightTuning.minPixels else {
            result.notes.append(String(format: "sky: only %d pixels can come back; left to the recipe", kept.count))
            return result
        }
        let target = AutoSky.target(for: scene.classes)
        let recipe = edit[.sky].exposure
        guard let solved = strength(target, kept.map(\.0), percentile: t.skyPercentile,
                                    full: Double(percentile(kept.map(\.1), t.skyPercentile)), edit: edit, masks: masks,
                                    { e, u in e[.sky].exposure = t.skyExposureFloor * u }) else {
            result.notes.append(String(format: "sky at or under its target %.0f: recipe's exposure %+.2f kept", target, recipe))
            return result
        }
        result.edit[.sky].exposure = min(t.skyExposureFloor * solved.strength, recipe)
        result.notes.append(String(format: "sky %.0f at the %.0fth → target %.0f (%.0f%% stuck white, left out): exposure %+.2f (recipe %+.2f)%@",
                                   solved.start, t.skyPercentile * 100, target, (1 - share) * 100, result.edit[.sky].exposure, recipe,
                                   solved.strength >= 1 ? ", at the floor" : ""))
        return result
    }
}
