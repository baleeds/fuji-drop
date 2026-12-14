@testable import LightsmithKit
import XCTest

/// A4's skin-tone line on the owner's portraits (`docs/AUTO-PLAN.md`, white balance): the skin
/// on the vectorscope (`Scene.skinHue`, as Auto measures it) as shot and in the owner's edit.
/// Needs LIGHTSMITH_SAMPLES=1.
final class SkinHueProbeTests: XCTestCase {
    func testSkinHue() throws {
        let labels = try SceneRuleTests.labels()
        let urls = AutoReference.rafs.filter { AutoReference.edit(for: $0) != nil }
        guard !urls.isEmpty else { throw XCTSkip("Needs the owner's edits and LIGHTSMITH_SAMPLES=1.") }
        let lines = try AutoReference.eachPhoto(urls) { url -> String? in
            let owner = AutoReference.edit(for: url)!
            let source = try EditRenderer.Source(url: url)
            let scene = try AutoAdjust.Scene(source, settings: owner)
            var shot = AutoAdjust.Values(owner); (shot.temperature, shot.tint) = (nil, nil)
            guard let hs = scene.skinHue(shot), let ho = scene.skinHue(AutoAdjust.Values(owner)) else { return nil }
            let name = url.deletingPathExtension().lastPathComponent
            let warmth = AutoReference.warmth(owner.temperature, source: source)
            return String(format: "HUE %@ %-10@ as shot: median %5.1f edge %5.1f chroma %4.1f | owner: median %5.1f edge %5.1f chroma %4.1f | %+5.1f mireds warmer, tint %+5.1f",
                          name, (labels[name] ?? []).map(\.rawValue).joined(separator: "+") as NSString, hs.median, hs.edge, hs.chroma,
                          ho.median, ho.edge, ho.chroma, warmth, AutoReference.tintShift(owner.tint, source: source))
        }
        lines.compactMap { $0 }.sorted().forEach { print($0) }
    }
}
