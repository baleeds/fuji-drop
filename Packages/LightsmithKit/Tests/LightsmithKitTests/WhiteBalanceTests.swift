@testable import LightsmithKit
import XCTest

/// A4's gate (`docs/AUTO-PLAN.md`, white balance): Auto's temperature against the owner's, in
/// mireds warmer than as shot; indoor against the share of the owner's correction the indoor
/// rule keeps (owner, Dec 1: their own went too far). Per light (the owner's labels): what the edits ask for on top of Auto, and
/// the skin's edge at Auto and in the owner's edit. Writes `build/auto-data/white-balance.json`.
/// Needs LIGHTSMITH_SAMPLES=1 and the owner's edits.
final class WhiteBalanceTests: XCTestCase {
    func testAgainstTheOwner() throws {
        let labels = try SceneRuleTests.labels()
        let urls = AutoReference.rafs.filter { AutoReference.edit(for: $0) != nil }
        guard !urls.isEmpty else { throw XCTSkip("Needs the owner's edits and LIGHTSMITH_SAMPLES=1.") }
        struct Row { let sample: String; let light: [AutoAdjust.SceneClass]; let shot, owner, target, auto: Double; let ownerTint, autoTint: Double
                     let autoEdge, ownerEdge: Double?; let notes: [String] }
        let rows = try AutoReference.eachPhoto(urls) { url -> Row in
            let sample = url.deletingPathExtension().lastPathComponent
            let owner = AutoReference.edit(for: url)!
            let source = try EditRenderer.Source(url: url)
            let scene = try AutoAdjust.Scene(source, settings: owner)
            let r = scene.solve(targets: AutoTuning.targets.adjusted(for: scene.classes), settings: owner)
            let light = labels[sample] ?? []
            let own = AutoReference.warmth(owner.temperature, source: source)
            let indoorShare = 1 - (AutoTuning.sceneRules[.indoor]?.skinHeld ?? 0)
            return Row(sample: sample, light: light, shot: 0, owner: own, target: light.contains(.indoor) ? indoorShare * own : own,
                       auto: AutoReference.warmth(r.values.temperature, source: source),
                       ownerTint: AutoReference.tintShift(owner.tint, source: source), autoTint: AutoReference.tintShift(r.values.tint, source: source),
                       autoEdge: scene.skinHue(r.values)?.edge, ownerEdge: scene.skinHue(AutoAdjust.Values(owner))?.edge,
                       notes: r.notes.filter { $0.hasPrefix("white balance") })
        }
        func mean(_ xs: [Double]) -> Double { xs.isEmpty ? .nan : xs.reduce(0, +) / Double(xs.count) }
        for r in rows {
            print(String(format: "%@ %-10@ warmer than shot: owner %+5.1f target %+5.1f auto %+5.1f | tint owner %+5.1f auto %+5.1f | skin edge auto %@ owner %@ | %@",
                         r.sample, r.light.map(\.rawValue).joined(separator: "+") as NSString, r.owner, r.target, r.auto, r.ownerTint, r.autoTint,
                         r.autoEdge.map { String(format: "%.0f", $0) } ?? "-", r.ownerEdge.map { String(format: "%.0f", $0) } ?? "-",
                         r.notes.first ?? ""))
        }
        print("\nPer light: target − Auto (mireds warmer), and error as shot → Auto")
        for c in AutoAdjust.SceneClass.lights {
            let mine = rows.filter { $0.light.contains(c) }
            guard !mine.isEmpty else { continue }
            let faces = mine.filter { $0.autoEdge != nil }, bare = mine.filter { $0.autoEdge == nil }
            print(String(format: "%@ (%d, %d with skin): asks %+.1f (no skin: %+.1f); error %.1f → %.1f", c.rawValue, mine.count, faces.count,
                         mean(mine.map { $0.target - $0.auto }), mean(bare.map { $0.target - $0.auto }),
                         mean(mine.map { abs($0.shot - $0.target) }), mean(mine.map { abs($0.auto - $0.target) })))
        }
        let shotError = mean(rows.map { abs($0.shot - $0.target) }), autoError = mean(rows.map { abs($0.auto - $0.target) })
        let portraits = rows.filter { $0.autoEdge != nil && $0.ownerEdge != nil }
        print(String(format: "\nAll %d: temperature error as shot %.1f → Auto %.1f mireds; with skin (%d) %.1f → %.1f; skin edge Auto − owner %.1f°",
                     rows.count, shotError, autoError, portraits.count, mean(portraits.map { abs($0.shot - $0.target) }),
                     mean(portraits.map { abs($0.auto - $0.target) }), mean(portraits.map { abs($0.autoEdge! - $0.ownerEdge!) })))
        print(String(format: "Tint error: as shot %.2f → Auto %.2f; with skin %.2f → %.2f", mean(rows.map { abs($0.ownerTint) }),
                     mean(rows.map { abs($0.autoTint - $0.ownerTint) }), mean(portraits.map { abs($0.ownerTint) }),
                     mean(portraits.map { abs($0.autoTint - $0.ownerTint) })))
        let json = rows.map { ["sample": $0.sample, "light": $0.light.map(\.rawValue), "shot": $0.shot, "owner": $0.owner,
                               "target": $0.target, "auto": $0.auto, "autoEdge": $0.autoEdge ?? NSNull(), "ownerEdge": $0.ownerEdge ?? NSNull()] as [String: Any] }
        try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]).write(to: try AutoReference.dataFile("white-balance.json"))
    }
}
