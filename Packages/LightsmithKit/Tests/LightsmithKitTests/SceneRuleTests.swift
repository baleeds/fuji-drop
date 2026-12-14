@testable import LightsmithKit
import XCTest

/// The scene rules (A8, `docs/AUTO-PLAN.md`) on the CI: blending by confidence.
final class SceneOffsetTests: XCTestCase {
    func testBlendScalesEachRuleByItsWeight() {
        let rules: [AutoAdjust.SceneClass: AutoAdjust.Offsets] = [
            .golden: .init(exposure: -0.1, highlights: -0.1), .shade: .init(exposure: 0.2, vibrance: 0.05),
        ]
        let o = AutoAdjust.Offsets.blended([.golden: 0.6, .shade: 0.3, .night: 1], rules: rules)
        XCTAssertEqual(o.exposure, -0.06 + 0.06, accuracy: 1e-9)
        XCTAssertEqual(o.highlights, -0.06, accuracy: 1e-9)
        XCTAssertEqual(o.vibrance, 0.015, accuracy: 1e-9)
        XCTAssertEqual(o.shadows, 0)
        XCTAssertEqual(AutoAdjust.Offsets.blended([:]), AutoAdjust.Offsets())
    }

    func testTheLightRaisesSkinHighlightsNotTheSkinCap() {
        let rules: [AutoAdjust.SceneClass: AutoAdjust.Offsets] = [.sun: .init(exposure: 0.1, skinTop: 10), .beach: .init(skinTop: 10)]
        let base = AutoTuning.targets
        let t = base.adjusted(for: [.sun: 1, .beach: 0.5], rules: rules)
        XCTAssertEqual(t.skinCap, base.skinCap)
        XCTAssertEqual(t.skinTop, 15, accuracy: 1e-9)
        XCTAssertEqual(t.meter.intercept, base.meter.intercept + 0.1, accuracy: 1e-9)
        XCTAssertEqual(base.adjusted(for: [:], rules: rules), base)
    }
}

/// Step 3 of the scene rules: each rule tested against the owner's edits, with the owner's light
/// labels (`tools/scene-light/labels.txt`) standing in for the classifier. Per light: what the
/// owner's edits ask for on top of Auto (mean of owner − Auto), and the mean error with no rules,
/// with that rule alone, and with all of them. Writes `build/auto-data/scene-rules.json`. Needs
/// LIGHTSMITH_SAMPLES=1 and the owner's edits.
///
/// Read with care: the meter and the dark-end lines were fitted on these same edits, so what a
/// light asks for here is what the fit couldn't already absorb.
final class SceneRuleTests: XCTestCase {
    /// The owner's labels: photo → the light classes marked Y.
    static func labels() throws -> [String: [AutoAdjust.SceneClass]] {
        let url = FilmPathProbeTests.repoRoot.appendingPathComponent("tools/scene-light/labels.txt")
        let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
        var out: [String: [AutoAdjust.SceneClass]] = [:]
        var photo: String?
        for line in lines where !line.hasPrefix("#") {
            let words = line.split(separator: " ").map(String.init)
            guard let first = words.first else { continue }
            if !line.hasPrefix(" ") { photo = first; continue }
            guard let photo else { continue }
            // "sun Y  shade N …"
            let marked = stride(from: 0, to: words.count - 1, by: 2).compactMap { i in
                words[i + 1].uppercased() == "Y" ? AutoAdjust.SceneClass(rawValue: words[i]) : nil
            }
            if !marked.isEmpty { out[photo] = marked }
        }
        return out
    }

    func testRulesAgainstTheOwner() throws {
        let labels = try Self.labels()
        let urls = AutoReference.rafs.filter {
            AutoReference.edit(for: $0) != nil && labels[$0.deletingPathExtension().lastPathComponent] != nil
        }
        guard !urls.isEmpty else { throw XCTSkip("Needs the owner's edits, their light labels and LIGHTSMITH_SAMPLES=1.") }
        /// The sliders reported: name (as `AutoReference.errors` keys them), Auto's value, the
        /// rule's offset, and the unit shown (exposure in EV, the rest ×100).
        let sliders: [(key: String, value: KeyPath<AutoAdjust.Values, Double>, rule: KeyPath<AutoAdjust.Offsets, Double>, unit: Double)] = [
            ("exposure", \.exposure, \.exposure, 1), ("highlights", \.highlights, \.highlights, 100),
            ("shadows", \.shadows, \.shadows, 100), ("vibrance", \.vibrance, \.vibrance, 100),
        ]
        let keys = sliders.map(\.key)
        let lights = AutoAdjust.SceneClass.lights

        struct Photo { let sample: String; let classes: [AutoAdjust.SceneClass]; let errors: [String: [String: Double]]
                       let asks: [String: Double]; let model: [AutoAdjust.SceneClass: Double] }
        let photos = try AutoReference.eachPhoto(urls) { url -> Photo in
            let sample = url.deletingPathExtension().lastPathComponent
            let classes = labels[sample]!
            let source = try EditRenderer.Source(url: url)
            let owner = try XCTUnwrap(AutoReference.edit(for: url))
            let scene = try AutoAdjust.Scene(source, settings: owner)
            // Labels as the classifier's probabilities: the Ys share it equally.
            let weights = Dictionary(uniqueKeysWithValues: classes.map { ($0, 1 / Double(classes.count)) })
            func run(_ w: [AutoAdjust.SceneClass: Double]) -> (AutoAdjust.Values, [String: Double]) {
                let r = scene.solve(targets: AutoTuning.targets.adjusted(for: w), settings: owner)
                return (r.values, AutoReference.errors(r.values, of: r.settings, against: owner, source: source))
            }
            var errors: [String: [String: Double]] = [:]
            let (plain, e0) = run([:])
            errors["none"] = e0
            errors["all"] = run(weights).1
            if !scene.classes.isEmpty { errors["model"] = run(scene.classes).1 }
            // One label: that rule alone is "all".
            for c in classes { errors[c.rawValue] = classes.count == 1 ? errors["all"] : run(weights.filter { $0.key == c }).1 }
            let ownerValues = AutoAdjust.Values(owner)
            let asks = Dictionary(uniqueKeysWithValues: sliders.map { ($0.key, (ownerValues[keyPath: $0.value] - plain[keyPath: $0.value]) * $0.unit) })
            return Photo(sample: sample, classes: classes, errors: errors, asks: asks, model: scene.classes)
        }
        for p in photos {
            print(String(format: "%@ [%@] owner − Auto: exposure %+.2f, highlights %+.0f, shadows %+.0f, vibrance %+.0f | error exposure %.2f → %.2f",
                         p.sample, p.classes.map(\.rawValue).joined(separator: ","), p.asks["exposure"]!, p.asks["highlights"]!,
                         p.asks["shadows"]!, p.asks["vibrance"]!, p.errors["none"]!["exposure"]!, p.errors["all"]!["exposure"]!))
            print("    classifier: " + SceneClassifier.describe(p.model))
        }

        func mean(_ xs: [Double]) -> Double { xs.isEmpty ? .nan : xs.reduce(0, +) / Double(xs.count) }
        var report: [String: Any] = [:]
        print("\nPer light (photos labelled with it): owner − Auto, and mean error none → rule alone")
        for c in lights {
            let mine = photos.filter { $0.classes.contains(c) }
            guard !mine.isEmpty else { print("\(c.rawValue): no photos"); continue }
            let rule = AutoTuning.sceneRules[c] ?? .init()
            var row: [String: Any] = ["photos": mine.map(\.sample)]
            let cols = sliders.map { slider -> String in
                let k = slider.key
                let ask = mean(mine.compactMap { $0.asks[k] })
                let before = mean(mine.compactMap { $0.errors["none"]?[k] })
                let after = mean(mine.compactMap { $0.errors[c.rawValue]?[k] })
                row[k] = ["asks": ask, "none": before, "rule": after]
                let r = rule[keyPath: slider.rule] * slider.unit
                return String(format: k == "exposure" ? "%@ asks %+.2f (rule %+.2f) err %.2f→%.2f" : "%@ asks %+.0f (rule %+.0f) err %.1f→%.1f",
                              k, ask, r, before, after)
            }
            report[c.rawValue] = row
            print("\(c.rawValue) (\(mine.count)): " + cols.joined(separator: "; "))
        }
        let totals = keys.map { k in
            String(format: "%@ %.2f → %.2f", k, mean(photos.compactMap { $0.errors["none"]?[k] }), mean(photos.compactMap { $0.errors["all"]?[k] }))
        }
        print("\nAll \(photos.count) labelled photos, no rules → all rules: " + totals.joined(separator: "; "))
        if photos.allSatisfy({ $0.errors["model"] != nil }) {
            let model = keys.map { k in String(format: "%@ %.2f", k, mean(photos.compactMap { $0.errors["model"]?[k] })) }
            let right = photos.filter { p in p.model.filter { lights.contains($0.key) }.max { $0.value < $1.value }.map { p.classes.contains($0.key) } ?? false }
            print("With the classifier's weights instead of the labels: " + model.joined(separator: "; ")
                  + " (its pick is one of the owner's on \(right.count) of \(photos.count))")
        }
        report["photos"] = photos.map { ["sample": $0.sample, "classes": $0.classes.map(\.rawValue), "asks": $0.asks, "errors": $0.errors,
                                         "model": Dictionary(uniqueKeysWithValues: $0.model.map { ($0.key.rawValue, $0.value) })] }
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: try AutoReference.dataFile("scene-rules.json"))
    }
}

/// Vision's check on CLIP's light (`SceneClassifier.combine`).
final class SceneEvidenceTests: XCTestCase {
    func testSunNeedsOutdoorsAndIndoorTakesOverOutdoorLight() {
        let light: [AutoAdjust.SceneClass: Double] = [.sun: 0.8, .golden: 0.2]
        // Nothing seen: no sun; seen outdoors surely: all of it.
        XCTAssertEqual(SceneClassifier.combine(light: light, seen: [:])[.sun], 0)
        XCTAssertEqual(SceneClassifier.combine(light: light, seen: ["blue_sky": 1])[.sun], 0.8)
        XCTAssertEqual(SceneClassifier.combine(light: light, seen: nil), light, "Vision failed: CLIP's light as it is")
        // On a stage at 0.65 (half way from the floor): outdoor lights halve, indoor gets the rest.
        let staged = SceneClassifier.combine(light: [.golden: 0.6, .indoor: 0.4], seen: ["performance": 0.65])
        XCTAssertEqual(staged[.golden]!, 0.3, accuracy: 1e-9)
        XCTAssertEqual(staged[.indoor]!, 0.7, accuracy: 1e-9)
        XCTAssertEqual(staged[.stage]!, 0.5, accuracy: 1e-9)
    }
}
