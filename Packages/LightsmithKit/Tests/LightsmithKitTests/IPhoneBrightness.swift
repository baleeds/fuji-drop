import Foundation
@testable import LightsmithKit

/// The iPhone's brightness as Auto's reference (Dec 21, `docs/AUTO-PLAN.md`, Exposure): Auto's
/// variants from one measurement of a photo, for `AppleLookProbeTests` to measure and
/// `WhiteBalancePairsTests` (session `iphone`) to show blind.
/// - `auto`: as Auto is: Shadows on the frame's areas, deepening the dark areas to the target.
/// - `auto-old`: Auto's Shadows fit on each pixel's neighbourhood, as before Dec 21.
/// - `push`: the owner's technique (Dec 22): Contrast pushed until both ends start to crush,
///   then Shadows and Highlights bring them back (`ContrastMode.pushRecover`).
/// LIGHTSMITH_VARIANTS (names, comma-separated) keeps only those.
enum IPhoneBrightness {
    static let names = ["auto", "auto-old", "push", "stretch"]

    static func env(_ key: String) -> Double? { ProcessInfo.processInfo.environment[key].flatMap(Double.init) }

    /// Each variant's settings for `source` (an unedited start), regions applied from `masks`.
    static func variants(_ source: EditRenderer.Source, masks: EditMasks) throws -> [(name: String, settings: EditSettings, notes: [String])] {
        let start = EditSettings.unedited(source)
        var old = start
        old.areaTone = false
        let scene = try AutoAdjust.Scene(source, settings: start)
        let recipes: [(String, EditSettings)] = [("auto", start), ("auto-old", old), ("push", start), ("stretch", start)]
        let keep = ProcessInfo.processInfo.environment["LIGHTSMITH_VARIANTS"].map { Set($0.split(separator: ",").map(String.init)) }
        return recipes.filter { keep?.contains($0.0) ?? true }.map { name, s in
            var targets = AutoTuning.targets
            targets.contrastMode = name == "push" ? .pushRecover : name == "stretch" ? .stretch : .fit
            let r = scene.solve(targets: targets.adjusted(for: scene.classes), settings: s).withRegions(masks)
            return (name: name, settings: r.settings, notes: r.notes)
        }
    }
}
