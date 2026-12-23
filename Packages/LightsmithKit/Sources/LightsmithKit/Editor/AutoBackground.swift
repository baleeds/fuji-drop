import Foundation

/// Auto pulls a bright background back behind people (`docs/AUTO-PLAN.md`, "Background pulled
/// behind people in shade"), in the region stage, as the owner does by hand: people in shade
/// before a sunny field (DSCF4840), on a sunny beach (DSCF0267), at a bright overlook (DSCF3213).
/// Exposing for the people pushes such a background up the stock's shoulder; the owner brings
/// it back with the Background's Exposure, Highlights to finish.
///
/// - **When**: a portrait (faces Auto counts, a Subject found), not snow (a snowy background
///   is meant to be bright), whose background's bright part meters `minGap` stops or more over
///   the Subject: the Background's `percentile` cells on the meter's grid, against the Subject's
///   mean. (Its mean misses it: what's beside the people, in their shade, is background too:
///   DSCF4840's UTV.) It eases in over the `ramp` stops under `minGap`.
/// - **How far**: a set pull, the owner's: `outdoor` in daylight, `indoor` for a lit room
///   behind (DSCF3628), mixed by Auto's indoor reading. The owner's three outdoor pulls sit at
///   one gap (+2.75 to +2.79), so whether it should grow with the gap isn't known: one pull.
/// - **The edge**: the Background's mask grown by `choke`: at −0.8 EV the Subject mask's reach
///   a pixel or two past the skin showed as a white rim (DSCF0267's arm); +0.15 drew a dark line.
///
/// On (`enabled`) since the owner checked the sheet (`BackgroundMeterDataTests`), Dec 9. Off
/// for now (owner, Dec 21): the iPhone's shade portraits lift the surroundings toward the faces
/// instead, and the area tone work tries that (`docs/AUTO-PLAN.md`, Exposure).
public enum AutoBackgroundTuning {
    /// Whether the editor pulls the background.
    public static let enabled = false
    /// The background's bright part over the Subject, stops, from which it's pulled in full; it
    /// eases in from `ramp` stops under. Of the 48 sample photos with a Subject, 8 at 2.5 or over
    /// (the owner's four edits at +2.75 to +2.97). From +2.0 the ramp reached DSCF0575 (−0.57,
    /// the owner's own −0.17) and DSCF3657; from +2.25 they're spared.
    public static let minGap = 2.5, ramp = 0.25
    /// The Background's cells, by its weight, read for its bright part.
    public static let percentile = 0.75
    /// The pull: Background Exposure (the whole layer's, the recipe's −0.13 within it) and
    /// Highlights. Outdoors the owner's mean of DSCF4840 (−1.0, −26), DSCF3213 (−0.7, −22) and
    /// DSCF0267 (−0.8, −30); a lit room behind, DSCF3628 (−0.4, −20).
    public static let outdoor = (exposure: -0.85, highlights: -0.26)
    public static let indoor = (exposure: -0.4, highlights: -0.20)
    /// The Background's mask grown (`MaskSteps.choke`) with the full pull.
    public static let choke = 0.08
}

public enum AutoBackground {
    /// The pull at `gap` (the background's bright part over the Subject, stops) with Auto's
    /// `indoor` reading (0…1); nil under the ramp. `share` 0…1: how much of the full pull.
    public static func pull(gap: Double, indoor: Double) -> (exposure: Double, highlights: Double, choke: Double, share: Double)? {
        let t = AutoBackgroundTuning.self
        let share = ramp(gap, t.minGap - t.ramp, t.minGap)
        guard share > 0 else { return nil }
        let k = min(max(indoor, 0), 1)
        func mixed(_ outdoor: Double, _ indoor: Double) -> Double { (outdoor + (indoor - outdoor) * k) * share }
        return (mixed(t.outdoor.exposure, t.indoor.exposure), mixed(t.outdoor.highlights, t.indoor.highlights),
                t.choke * share, share)
    }
}

extension AutoAdjust.Scene {
    /// The background's bright part over the Subject, stops: the Background's
    /// `AutoBackgroundTuning.percentile` cells (by one less the Subject's weight, held to
    /// `AutoTuning.meterRange`) against the Subject's mean (`meter`); nil without a Subject.
    public var backgroundGap: Double? {
        guard meter.subject else { return nil }
        let background = subjectWeights.map { 1 - $0 }
        guard background.reduce(0, +) >= 1 else { return nil }
        // Held to the meter's range, as the Subject's mean is.
        let range = AutoTuning.meterRange
        let means = lightGrid.means.map { min(max($0, range.lowerBound), range.upperBound) }
        return weightedPercentile(means, background, AutoBackgroundTuning.percentile) - meter.mean
    }
}

extension AutoAdjust.Result {
    /// With the Background pulled where it meters well over the people (`AutoBackground`); as it
    /// is otherwise (not a portrait, no Subject, snow, or a background near the people's light).
    func withBackgroundPull(found: AutoAdjust.Found) -> AutoAdjust.Result {
        guard let scene, found.isPortrait, found.snow <= AutoRegionTuning.skySnowFloor,
              let gap = scene.backgroundGap else { return self }
        var result = self
        guard let pull = AutoBackground.pull(gap: gap, indoor: scene.classes[.indoor] ?? 0) else {
            result.notes.append(String(format: "background %+.1f stops over the subject: left to the recipe", gap))
            return result
        }
        // The pull is the layer's whole Exposure: the recipe's darkening is within it.
        result.edit[.background].exposure = min(edit[.background].exposure, pull.exposure)
        result.edit[.background].highlights = pull.highlights
        if let i = result.edit.layerIndex(.background) { result.edit.layers[i].steps.choke = pull.choke }
        result.notes.append(String(format: "background %+.1f stops over the subject%@: exposure %+.2f, highlights %+.0f, choke %+.0f",
                                   gap, pull.share < 1 ? String(format: " (%.0f%% of the pull)", pull.share * 100) : "",
                                   result.edit[.background].exposure, pull.highlights * 100, pull.choke * 100))
        return result
    }
}
