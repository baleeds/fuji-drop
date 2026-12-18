import Foundation
@testable import LightsmithKit
import XCTest

/// A5's recipe (`AutoAdjust.regions`) on the CI: which regions get it.
final class RegionRecipeTests: XCTestCase {
    /// A portrait: faces, the background darker and softer, the subject's detail; the sky and
    /// mountains only their detail, nothing on the whole frame.
    func testFacesGetTheFaceRecipeAndLeaveSkyAlone() {
        let (s, _) = AutoAdjust.regions(.init(faces: 2, subject: true, sky: 0.4, mountains: 0.3), on: EditSettings())
        XCTAssertEqual(s.faceTeeth, AutoRegionTuning.faceTeeth)
        XCTAssertEqual(s.faceHair, 0.30)
        XCTAssertEqual([s.faceBrowShadow, s.faceUnderEyes], [AutoRegionTuning.faceBrowShadow, AutoRegionTuning.faceUnderEyes])
        XCTAssertEqual(s[.skin], AutoRegionTuning.skin)
        XCTAssertEqual(s[.background], AutoRegionTuning.background)
        XCTAssertEqual(s[.subject], AutoRegionTuning.portraitSubject)
        XCTAssertEqual(s[.subject].texture, 0.06)
        XCTAssertEqual(s[.background].texture, -0.08)
        XCTAssertEqual(s[.sky], .init(clarity: 0.03, texture: -0.25, sharpening: -0.05), "the sky's detail only")
        XCTAssertEqual(s[.mountains], .init(clarity: 0.02, sharpening: 0.05))
        XCTAssertEqual([s.dehaze, s.texture, s.clarity, s.sharpening], [0, 0, 0, 0])
    }

    /// Not a portrait: Texture +8, Clarity +2 and Sharpening +8 on the whole frame, each region's
    /// detail on top; the sky's and greenery's Sharpening stays what it is in a portrait. Walls
    /// and ground get no mask, greenery only its Sharpening taken back (owner, Dec 9).
    func testLandscapeDetail() {
        let (s, notes) = AutoAdjust.regions(.init(sky: 0.4, regions: [.greenery, .walls, .windows, .ground]), on: EditSettings())
        XCTAssertEqual([s.texture, s.clarity, s.sharpening], [0.08, 0.02, 0.08])
        for region in [MaskRegion.walls, .ground] { XCTAssertTrue(s[region].isIdentity, "\(region) not added") }
        XCTAssertEqual(s[.greenery], .init(sharpening: -0.08), "greenery: the whole frame's Sharpening taken back, nothing else")
        XCTAssertEqual(s.sharpening + s[.sky].sharpening, -0.05, accuracy: 1e-12, "the sky as in a portrait")
        let again = AutoAdjust.regions(.init(sky: 0.4, regions: [.greenery]), on: s).settings
        XCTAssertEqual(again.sharpening + again[.greenery].sharpening, 0, accuracy: 1e-12, "Auto again: still unsharpened")
        XCTAssertEqual(again.sharpening + again[.sky].sharpening, -0.05, accuracy: 1e-12)
        XCTAssertTrue(s[.windows].isIdentity, "no detail sliders")
        XCTAssertEqual(s[.sky].texture, -0.25)
        XCTAssertEqual(s[.sky].contrast, AutoRegionTuning.skyContrast, "and the rest of the sky's recipe")
        XCTAssertTrue(notes.contains { $0.hasPrefix("detail") && $0.contains("sky -25/+3/-13") }, notes.joined(separator: "; "))
        var own = EditSettings()
        own.texture = -0.2
        let kept = AutoAdjust.regions(.init(sky: 0.4), on: own).settings
        XCTAssertEqual([kept.texture, kept.sharpening], [-0.2, 0], "the edit's own kept")
        XCTAssertEqual(kept[.sky].sharpening, -0.05, "the edit's own Sharpening not taken off")
        var people = AutoAdjust.Found(subject: true, sky: 0.4, regions: [.greenery])
        people.personSubject = 0.6
        let person = AutoAdjust.regions(people, on: EditSettings()).settings
        XCTAssertEqual([person.texture, person.sharpening], [0.08, 0], "no Sharpening when the Subject is a person")
        XCTAssertTrue(person[.greenery].isIdentity, "nothing to take back: no greenery mask")
        people.personSubject = 0.1
        XCTAssertEqual(AutoAdjust.regions(people, on: EditSettings()).settings.sharpening, 0.08, "a person beside the Subject")
    }

    func testLandscapeGetsSkyAndMountainsWhenTheyFillEnough() {
        let (s, _) = AutoAdjust.regions(.init(subject: true, sky: 0.3, mountains: 0.25), on: EditSettings())
        func noDetail(_ a: EditSettings.MaskAdjustments) -> EditSettings.MaskAdjustments {
            var a = a
            a.detail = .init()
            return a
        }
        XCTAssertEqual(s[.subject], AutoRegionTuning.subject)
        XCTAssertEqual(noDetail(s[.sky]), noDetail(AutoRegionTuning.sky))
        XCTAssertEqual(noDetail(s[.mountains]), noDetail(AutoRegionTuning.mountains))
        XCTAssertEqual(s.dehaze, AutoRegionTuning.landscapeDehaze)
        XCTAssertEqual(s.saturation, AutoRegionTuning.landscapeSaturation)
        XCTAssertFalse(s.usesFaces)
        // Too small for the sky's and mountains' recipes: their detail only.
        let (small, _) = AutoAdjust.regions(.init(sky: 0.05, mountains: 0.1), on: EditSettings())
        XCTAssertEqual(noDetail(small[.sky]), .init())
        XCTAssertEqual(noDetail(small[.mountains]), .init())
        XCTAssertEqual(small[.sky].texture, -0.25)
    }

    func testSkyFollowsItsColourAndHaze() {
        let t = AutoRegionTuning.self
        let dusk = t.sky(colour: SIMD3(51, 26, 20)), clear = t.sky(colour: SIMD3(64, -2, -30))
        let hazy = t.sky(colour: SIMD3(94, -6, -10)), grey = t.sky(colour: SIMD3(84, 2, 0))
        XCTAssertGreaterThan(dusk.temperature, t.temperature(forWarmth: 0.1))
        XCTAssertLessThan(clear.temperature, t.temperature(forWarmth: -0.05))
        XCTAssertEqual(grey.temperature, 0)
        XCTAssertGreaterThan(hazy.dehaze, clear.dehaze + 0.05)
        XCTAssertEqual(grey.dehaze, t.skyDehaze)
        XCTAssertEqual(clear.contrast, t.skyContrast)
        XCTAssertLessThan(hazy.exposure, -0.2)
        XCTAssertEqual(clear.exposure, 0)
        XCTAssertEqual(grey.exposure, 0)
        XCTAssertEqual(t.sky(colour: SIMD3(70, -6, -10)).exposure, 0, "hazy but not bright")
    }

    func testASnowySkyIsNotDarkened() {
        let t = AutoRegionTuning.self, washed = SIMD3(94.0, -6, -10)
        let snowy = t.sky(colour: washed, snow: 0.85)
        XCTAssertEqual(snowy.exposure, 0)
        XCTAssertEqual(snowy.contrast, t.skyContrast, "the rest of the recipe stays")
        XCTAssertGreaterThan(snowy.dehaze, t.skyDehaze + 0.05)
        XCTAssertLessThan(t.sky(colour: washed, snow: 0.4).exposure, -0.2, "a little snow doesn't count")
        var found = AutoAdjust.Found(sky: 0.4)
        (found.skyColour, found.snow) = (washed, 0.85)
        XCTAssertEqual(AutoAdjust.regions(found, on: EditSettings()).settings[.sky].exposure, 0)
    }

    func testAFaceAtTheEdgeIsEnhancedButLeavesTheLandscape() {
        let (s, _) = AutoAdjust.regions(.init(faces: 1, portraitFaces: 0, subject: true, sky: 0.4), on: EditSettings())
        XCTAssertEqual(s.faceTeeth, AutoRegionTuning.faceTeeth)
        XCTAssertEqual(s[.sky].contrast, AutoRegionTuning.skyContrast)
        XCTAssertEqual(s[.subject], AutoRegionTuning.subject)
        XCTAssertTrue(s[.background].isIdentity)
    }

    func testLandscapeKeepsTheEditsOwnDehazeAndSaturation() {
        var start = EditSettings()
        start.saturation = -0.5
        let (s, _) = AutoAdjust.regions(.init(sky: 0.4), on: start)
        XCTAssertEqual(s.saturation, -0.5)
        XCTAssertEqual(s.dehaze, AutoRegionTuning.landscapeDehaze)
    }

    func testChangesListWhatAutoSetAsTheSlidersShowIt() {
        var after = EditSettings()
        (after.exposure, after.highlights, after.temperature) = (0.62, -0.25, 5300)
        after = AutoAdjust.regions(.init(sky: 0.4), on: after).settings
        let changes = AutoAdjust.changes(from: EditSettings(), to: after, asShot: (5000, 2))
        func find(_ tool: String, _ name: String) -> AutoAdjust.Change? { changes.first { $0.tool == tool && $0.name == name } }
        XCTAssertEqual(find("Light", "Exposure")?.after, "+0.62 EV")
        XCTAssertEqual(find("Light", "Highlights")?.after, "-25")
        XCTAssertEqual(find("Light", "Temperature")?.before, "5000 K (as shot)")
        XCTAssertEqual(find("Light", "Temperature")?.after, "5300 K")
        XCTAssertNil(find("Light", "Tint"))
        XCTAssertEqual(find("Mask: Sky", "Contrast")?.after, "+15")
        XCTAssertEqual(changes.first?.tool, "Light")
    }

    /// Auto sets detail only through sliders the region shows.
    func testDetailOnlyThroughShownSliders() {
        let set = AutoRegionTuning.regionDetail
            + [(.subject, AutoRegionTuning.portraitSubject), (.background, AutoRegionTuning.background)]
        for (region, d) in set {
            for slider in [MaskSlider.texture, .clarity, .sharpening] where d[keyPath: slider.keyPath] != 0 {
                XCTAssertTrue(region.sliders.contains(slider), "\(region) \(slider)")
            }
        }
    }

    func testRegionsItDoesNotSetAreKept() {
        var start = EditSettings()
        start[.water] = .init(saturation: 0.2)
        let (s, _) = AutoAdjust.regions(.init(sky: 0.5), on: start)
        XCTAssertEqual(s[.water], start[.water])
    }
}

/// A5 against the owner's edits: what the editor's masks find (`EditMasks`) beside the owner's
/// region and face values, and the recipe's error (each slider ×100, summed per photo) against
/// setting nothing. Writes `build/auto-data/regions.json`. Needs LIGHTSMITH_SAMPLES=1.
final class RegionTests: XCTestCase {
    /// Every value the recipe can set, ×100.
    static func values(_ s: EditSettings) -> [String: Double] {
        var out = ["dehaze": s.dehaze, "saturation": s.saturation, "face.skin": s.faceSkin, "face.eyes": s.faceEyes, "face.teeth": s.faceTeeth, "face.lips": s.faceLips]
        for region in MaskRegion.allCases {
            let m = s[region]
            for (k, v) in [("exposure", m.exposure), ("contrast", m.contrast), ("dehaze", m.dehaze), ("clarity", m.clarity),
                           ("texture", m.texture), ("sharpening", m.sharpening),
                           ("temperature", m.temperature), ("tint", m.tint), ("saturation", m.saturation)] {
                out["\(region.rawValue).\(k)"] = v
            }
        }
        return out.mapValues { $0 * 100 }
    }

    func testRecipeAgainstTheOwner() throws {
        let urls = AutoReference.rafs.filter { AutoReference.edit(for: $0) != nil }
        try XCTSkipIf(urls.isEmpty, "no edits (LIGHTSMITH_SAMPLES=1)")
        let rows: [[String: Any]] = try AutoReference.eachPhoto(urls) { url in
            let owner = AutoReference.edit(for: url)!
            let source = try EditRenderer.Source(url: url)
            let masks = try EditMasks.measure(source)
            var found: [String: Double] = [:]
            for region in MaskRegion.allCases where masks.has(region) {
                found[region.rawValue] = masks.coverage(region) ?? 0
            }
            let width = Double(EditAnalysis.decodeLongEdge)
            let solved = try AutoAdjust.solve(source, settings: EditSettings.unedited(source))
            let r = solved.withRegions(masks)
            let auto = r.settings, notes = Array(r.notes.dropFirst(solved.notes.count))
            let o = Self.values(owner), a = Self.values(auto), zero = Self.values(EditSettings())
            // Detail (Texture, Clarity, Sharpening) is the owner's own recipe since Dec 2, set after
            // these edits: not judged against them.
            let judged = o.keys.filter { k in ![".texture", ".clarity", ".sharpening"].contains { k.hasSuffix($0) } }
            func error(_ x: [String: Double]) -> Double { judged.reduce(0) { $0 + abs(x[$1]! - o[$1]!) } }
            return [
                "photo": url.deletingPathExtension().lastPathComponent,
                "found": found, "faces": (masks.faces?.faces ?? []).map { $0.width / width },
                "owner": o.filter { abs($0.value) > 0.1 }, "auto": a.filter { abs($0.value) > 0.1 },
                "error": error(a), "errorNone": error(zero), "notes": notes, "dehaze": owner.dehaze,
            ]
        }
        for r in rows {
            let owner = (r["owner"] as! [String: Double]).filter { $0.key.hasPrefix("sky.") }.sorted { $0.key < $1.key }
                .map { String(format: "%@ %+.0f", String($0.key.dropFirst(4)), $0.value) }.joined(separator: ", ")
            print(String(format: "%@: error %4.1f (nothing %4.1f) · %@%@", r["photo"] as! String, r["error"] as! Double,
                         r["errorNone"] as! Double, (r["notes"] as! [String]).joined(separator: "; "),
                         owner.isEmpty ? "" : " · owner's sky ×100: " + owner))
        }
        let mean = rows.map { $0["error"] as! Double }.reduce(0, +) / Double(rows.count)
        let none = rows.map { $0["errorNone"] as! Double }.reduce(0, +) / Double(rows.count)
        print(String(format: "Regions on %d edits: error per photo %.1f, setting nothing %.1f", rows.count, mean, none))
        let data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: AutoReference.dataFile("regions.json"))
        XCTAssertLessThan(mean, none / 2)
    }
}
