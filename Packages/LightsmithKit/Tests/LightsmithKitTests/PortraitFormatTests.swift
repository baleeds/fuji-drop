import CoreImage
@testable import LightsmithKit
import XCTest

/// Version 32, the Portrait plan's format (docs/PORTRAIT-PLAN.md, milestone 1): older edits open as
/// the plan says, and each new key renders.
final class PortraitFormatTests: XCTestCase {
    private func decode(_ json: String) throws -> EditSettings {
        try XCTUnwrap(EditSettings.decode(Data(json.utf8)))
    }

    // MARK: Older edits

    /// A mask's Warmth and Hue, and Skin's (as layers, and as version-16 fields), are dropped; the
    /// rest of the mask stays, and the edit saves without them.
    func testOlderEditsDropWarmthAndHue() throws {
        // A version-31 edit's layers, with Warmth and Hue put back in as it stored them.
        var made = EditSettings()
        made[.sky] = .init(exposure: -0.5)
        made[.skin] = .init(saturation: 0.04)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: made.encoded()) as? [String: Any])
        var stored = try XCTUnwrap(json["layers"] as? [[String: Any]])
        for i in stored.indices {
            var a = stored[i]["adjustments"] as? [String: Any] ?? [:]
            (a["warmth"], a["hue"]) = (0.2, -0.1)
            stored[i]["adjustments"] = a
        }
        (json["layers"], json["version"]) = (stored, 31)
        let layers = try XCTUnwrap(EditSettings.decode(JSONSerialization.data(withJSONObject: json)))
        XCTAssertEqual(layers[.sky], .init(exposure: -0.5))
        XCTAssertEqual(layers[.skin], .init(saturation: 0.04))
        let saved = String(decoding: try layers.encoded(), as: UTF8.self)
        XCTAssertFalse(saved.contains("warmth") || saved.contains("\"hue\""), saved)
        XCTAssertLessThan(layers.forStorage.version, EditSettings.portraitVersion, "nothing new: saved as before")

        let fields = try decode(#"{"version":16,"skinWarmth":0.1,"skinHue":0.2,"skinSaturation":0.05,"sky":{"warmth":0.3}}"#)
        XCTAssertEqual(fields[.skin], .init(saturation: 0.05))
        XCTAssertNil(fields.layers.first { $0.region == .sky }.flatMap { $0.adjustments.isIdentity ? nil : $0 },
                     "a sky with only Warmth changes nothing")
    }

    /// Eyes' and Hair's one value is read into both halves.
    func testOlderEyesAndHairFillBothHalves() throws {
        let s = try decode(#"{"version":31,"faceEyes":0.3,"faceHair":0.4}"#)
        XCTAssertEqual([s.faceEyeWhites, s.faceIris, s.faceHairDefinition, s.faceHairColor], [0.3, 0.3, 0.4, 0.4])
        let early = try decode(#"{"version":6,"faceEnhance":0.5}"#)
        XCTAssertEqual([early.faceEyeWhites, early.faceIris], [0.5, 0.5], "the one early amount too")
    }

    // MARK: Eyes and Hair apart

    /// The first halves keep the old keys, which older apps read as both; equal halves save as
    /// before, apart as 32.
    func testFacePairsSaveApartOnlyWhenTheyDiffer() throws {
        var s = EditSettings()
        s.faceEyes = 0.3
        s.faceHair = 0.3
        XCTAssertEqual([s.faceEyeWhites, s.faceIris, s.faceHairDefinition, s.faceHairColor], [0.3, 0.3, 0.3, 0.3])
        var json = String(decoding: try s.encoded(), as: UTF8.self)
        XCTAssertTrue(json.contains("\"faceEyes\":0.3") && json.contains("\"faceHair\":0.3"), json)
        XCTAssertLessThan(s.forStorage.version, EditSettings.portraitVersion)

        // Auto's: Temperature on Skin and Sky keeps it open to version-31 apps.
        var auto = EditSettings()
        (auto[.skin], auto[.sky]) = (AutoRegionTuning.skin, AutoRegionTuning.sky(colour: SIMD3(51, 26, 20)))
        auto.faceEyes = AutoRegionTuning.faceEyes
        XCTAssertLessThan(auto.forStorage.version, EditSettings.portraitVersion)

        s.faceIris = 0.6
        s.faceHairColor = 0
        XCTAssertEqual(s.forStorage.version, EditSettings.portraitVersion)
        json = String(decoding: try s.encoded(), as: UTF8.self)
        XCTAssertTrue(json.contains("\"faceIris\":0.6") && json.contains("\"faceHairColor\":0"), json)
        let back = try XCTUnwrap(EditSettings.decode(s.encoded()))
        XCTAssertEqual(back, s)
        XCTAssertEqual([back.faceEyeWhites, back.faceIris, back.faceHairDefinition, back.faceHairColor], [0.3, 0.6, 0.3, 0])

        // Brought together again, the edit no longer needs 32.
        s.faceIris = 0.3
        s.faceHairColor = 0.3
        XCTAssertLessThan(s.forStorage.version, EditSettings.portraitVersion)
    }

    /// Moving one half leaves the other where it was; both at once (Auto, today's editors) sets both.
    func testOneHalfMovesAlone() {
        var s = EditSettings()
        s.faceEyes = 0.3
        s.faceEyeWhites = 0.7
        XCTAssertEqual([s.faceEyeWhites, s.faceIris], [0.7, 0.3])
        s.faceHair = 0.2
        s.faceHairDefinition = 0
        XCTAssertEqual([s.faceHairDefinition, s.faceHairColor], [0, 0.2])
        XCTAssertTrue(s.usesFaces, "Hair's Color alone is Face Enhance")
        s.faceEyes = 0.5
        XCTAssertEqual([s.faceEyeWhites, s.faceIris], [0.5, 0.5])
        s.clearFaceEnhance()
        XCTAssertFalse(s.usesFaces)
        XCTAssertEqual(s, EditSettings())
    }

    /// Copying the Masks part (Reset, paste) takes both halves.
    func testCopyingFacesTakesBothHalves() {
        var a = EditSettings()
        (a.faceEyeWhites, a.faceIris, a.faceHairDefinition, a.faceHairColor) = (0.1, 0.9, 0.4, 0.2)
        var b = EditSettings()
        b.copy(.masks, from: a)
        XCTAssertEqual([b.faceEyeWhites, b.faceIris, b.faceHairDefinition, b.faceHairColor], [0.1, 0.9, 0.4, 0.2])
        XCTAssertFalse(b.differs(in: .masks, from: a))
    }

    // MARK: Masks' new keys

    /// Shadows, Ranges and Offset in a mask, and Highlights on a region that lacked it, save as 32;
    /// Temperature and Tint anywhere (version 31 read and rendered them on any region) and Skin's
    /// Highlights, as before.
    func testNewMaskKeysSaveAs32() throws {
        func version(_ region: MaskRegion, _ set: (inout EditSettings.MaskAdjustments) -> Void) -> Int {
            var s = EditSettings()
            var a = EditSettings.MaskAdjustments()
            set(&a)
            s[region] = a
            return s.forStorage.version
        }
        let v = EditSettings.portraitVersion
        XCTAssertEqual(version(.sky) { $0.shadows = 0.3 }, v)
        XCTAssertEqual(version(.person) { $0.shadows = 0.3 }, v, "Portrait's Person")
        XCTAssertEqual(version(.person) { $0.highlights = -0.3 }, v)
        XCTAssertLessThan(version(.sky) { $0.temperature = 0.2 }, v)
        XCTAssertLessThan(version(.skin) { $0.tint = -0.2 }, v, "Skin's Tint")
        XCTAssertEqual(version(.greenery) { $0.colorStudio.master = .init(hue: 120, saturation: 0.1) }, v)
        XCTAssertLessThan(version(.windows) { $0.temperature = 0.2 }, v)
        XCTAssertLessThan(version(.skin) { $0.highlights = -0.4 }, v)
        XCTAssertLessThan(version(.sky) { $0.saturation = 0.2 }, v)

        var s = EditSettings()
        s[.sky] = .init(shadows: 0.4, temperature: 0.2, tint: -0.1)
        var range = ColorRange.Preset.blue.range
        range.saturation = 0.3
        s[.sky].colorStudio.ranges = [range]
        s[.sky].colorStudio.master = .init(hue: 200, saturation: 0.05)
        let back = try XCTUnwrap(EditSettings.decode(s.encoded()))
        XCTAssertEqual(back, s)
        XCTAssertEqual(back[.sky].shadows, 0.4)
        XCTAssertEqual(back[.sky].colorStudio.ranges.first?.saturation, 0.3)
    }

    /// Every scene and drawn mask has the same sliders, in Light, Color and Detail (Lens Blur last).
    func testOneSliderSetForEveryMask() {
        for region in MaskRegion.allCases + MaskRegion.drawn + [.people] where !region.isPeople {
            XCTAssertEqual(region.sliderSections.map(\.title), ["Light", "Color", "Detail"], "\(region)")
            XCTAssertEqual(region.sliderSections.flatMap(\.sliders), MaskRegion.sharedSliders + [.lensBlur], "\(region)")
            XCTAssertTrue(region.hasColorTools)
        }
    }

    /// A mask keeps the colour editor's ranges and Offset only: no Density, curves or warp.
    func testAMasksColourEditorIsRangesAndOffset() {
        var a = EditSettings.MaskAdjustments()
        var studio = ColorStudio()
        studio.density = 0.5
        a.colorStudio = studio
        XCTAssertNil(a.studio, "Density alone: nothing kept")
        XCTAssertTrue(a.isIdentity)
        studio.master = .init(hue: 40, saturation: 0.1)
        a.colorStudio = studio
        XCTAssertEqual(a.colorStudio.density, 0)
        XCTAssertFalse(a.colorStudio.master.isIdentity)
        XCTAssertFalse(a.isIdentity)
        XCTAssertTrue(a.usesColorTools)
    }

    // MARK: Rendering

    /// Shadows lifts a region's dark end, deepens it negative, leaves its bright end and black.
    func testShadowsIsAToe() throws {
        let stock = try XCTUnwrap(StockLibrary.standard)
        let e = CGRect(x: 0, y: 0, width: 3, height: 1)
        // Black, a dark grey (about 4 stops under mid-grey), and a bright one.
        func patch(_ v: Double, _ x: CGFloat) -> CIImage {
            CIImage(color: CIColor(red: v, green: v, blue: v, colorSpace: EditRenderer.linearSRGB)!)
                .cropped(to: CGRect(x: x, y: 0, width: 1, height: 1))
        }
        let light = patch(0, 0).composited(over: patch(0.012, 1)).composited(over: patch(0.6, 2))
        let mask = CIImage(color: .white).cropped(to: e)
        func tone(_ shadows: Double) -> [Float] {
            let out = FilmLight.maskedTone(light, mask: mask, adjustments: .init(shadows: shadows), region: .sky, pivot: 0.18,
                                           base: EditRenderer.grey(light), shift: 0, stock: stock, exposure: 0)
            let px = EditRenderer.rgbaFloats(out, bounds: e, colorSpace: EditRenderer.linearSRGB)
            return [px[0], px[4], px[8]]
        }
        let none = tone(0), lifted = tone(1), deepened = tone(-1)
        XCTAssertEqual(none[1], 0.012, accuracy: 1e-4)
        XCTAssertGreaterThan(lifted[1], 0.012 * 1.5, "the dark grey lifted")
        XCTAssertLessThan(deepened[1], 0.012 / 1.5, "and deepened")
        XCTAssertEqual(lifted[2], 0.6, accuracy: 0.6 * 0.02, "the bright end stays")
        XCTAssertEqual(lifted[0], 0, accuracy: 1e-5, "black stays black")
    }

    /// A drawn mask's Shadows, Temperature and Tint, and ranges and Offset each change the render
    /// (they reach the renderer), only where the mask is.
    func testNewMaskKeysRender() throws {
        let source = try EditRendererTests().fixture()
        let base = EditSettings.unedited(source)
        func rendered(exposure: Double, _ set: (inout EditSettings.MaskAdjustments) -> Void) throws -> (plain: [Float], out: [Float]) {
            var s = base
            s.exposure = exposure
            let plain = try pixels(EditRenderer.render(source, settings: s))
            let id = s.addMaskItem(.linearGradient)
            set(&s[layer: id])
            return (plain, try pixels(EditRenderer.render(source, settings: s)))
        }
        // Shadows on a dark frame (both halves under its knee), the rest as it opens.
        for (name, exposure, set) in [
            ("shadows", -3, { (a: inout EditSettings.MaskAdjustments) in a.shadows = 1 }),
            ("temperature", 0, { $0.temperature = 0.8 }),
            ("tint", 0, { $0.tint = 0.8 }),
            ("highlights", 0, { $0.highlights = -1 }),
            ("offset", 0, { $0.colorStudio.master = .init(hue: 200, saturation: 0.3) }),
        ] as [(String, Double, (inout EditSettings.MaskAdjustments) -> Void)] {
            let (plain, out) = try rendered(exposure: exposure, set)
            XCTAssertGreaterThan(zip(out, plain).map { abs($0 - $1) }.max() ?? 0, 0.005, "\(name) renders")
        }
    }

    /// Eye Whites and Iris, and Hair's Definition and Color, each work on their own.
    func testFaceHalvesRenderApart() throws {
        let e = CGRect(x: 0, y: 0, width: 200, height: 200)
        // A reddish picture with fine stripes (detail for Definition).
        let stripes = CIFilter(name: "CIStripesGenerator", parameters: [
            "inputColor0": CIColor(red: 0.6, green: 0.35, blue: 0.3), "inputColor1": CIColor(red: 0.5, green: 0.3, blue: 0.25),
            "inputWidth": 1.5,
        ])!.outputImage!.cropped(to: e)
        func square(_ r: CGRect) -> CIImage { CIImage(color: .white).cropped(to: r).composited(over: CIImage(color: .black).cropped(to: e)) }
        let irisArea = CGRect(x: 60, y: 100, width: 30, height: 30), whitesArea = CGRect(x: 110, y: 100, width: 30, height: 30)
        let hairArea = CGRect(x: 0, y: 160, width: 200, height: 40)
        let face = FaceParts.Face(bounds: CGRect(x: 50, y: 40, width: 100, height: 120), roll: 0, eyesOpen: 0.3, mouthOpen: 0, points: [])
        let faces = FaceParts(faces: [face], masks: [.iris: square(irisArea), .eyeWhites: square(whitesArea), .hair: square(hairArea)])
        func render(whites: Double = 0, iris: Double = 0, hair: Double = 0, hairColor: Double = 0) -> CIImage {
            EditRenderer.faceEnhance(stripes, guide: stripes, skin: 0, eyeWhites: whites, iris: iris, teeth: 0, lips: 0,
                                     hair: hair, hairColor: hairColor, faces: faces)
        }
        func changed(_ image: CIImage, in r: CGRect) -> Float {
            let a = EditRenderer.rgbaFloats(image, bounds: r, colorSpace: EditRenderer.linearSRGB)
            let b = EditRenderer.rgbaFloats(stripes, bounds: r, colorSpace: EditRenderer.linearSRGB)
            return zip(a, b).map { abs($0 - $1) }.max() ?? 0
        }
        let whites = render(whites: 1), iris = render(iris: 1)
        XCTAssertGreaterThan(changed(whites, in: whitesArea.insetBy(dx: 8, dy: 8)), 0.02)
        XCTAssertLessThan(changed(whites, in: irisArea.insetBy(dx: 8, dy: 8)), 0.002, "Eye Whites leaves the iris")
        XCTAssertGreaterThan(changed(iris, in: irisArea.insetBy(dx: 8, dy: 8)), 0.02)
        XCTAssertLessThan(changed(iris, in: whitesArea.insetBy(dx: 8, dy: 8)), 0.002, "Iris leaves the whites")

        // Color: more saturated; Definition alone keeps the hair's mean colour.
        func meanChroma(_ image: CIImage) -> Float {
            let px = EditRenderer.rgbaFloats(image, bounds: hairArea.insetBy(dx: 10, dy: 10), colorSpace: EditRenderer.linearSRGB)
            var sum: Float = 0
            for i in stride(from: 0, to: px.count, by: 4) { sum += max(px[i], px[i + 1], px[i + 2]) - min(px[i], px[i + 1], px[i + 2]) }
            return sum / Float(px.count / 4)
        }
        let before = meanChroma(stripes)
        XCTAssertGreaterThan(meanChroma(render(hairColor: 1)), before * 1.05, "Color: richer")
        XCTAssertEqual(meanChroma(render(hair: 1)), before, accuracy: before * 0.03, "Definition: the colour kept")
        XCTAssertGreaterThan(changed(render(hair: 1), in: hairArea.insetBy(dx: 10, dy: 10)), 0.002, "Definition changes the strands")
    }

    private func pixels(_ image: CIImage) -> [Float] {
        EditRenderer.rgbaFloats(image, bounds: image.extent.integral, colorSpace: EditRenderer.linearSRGB)
    }

    // MARK: Portrait and the People mask (step 2.3)

    /// Portrait's Person and Skin are the person and skin layers: moving one adds both, and they
    /// aren't in the Masks list; Reset takes them and Face Enhance back to none.
    func testPortraitIsThePersonAndSkinLayers() {
        var s = EditSettings()
        XCTAssertFalse(s.isAdjusted(.tool(.portrait), fresh: EditSettings()))
        s[.person].shadows = 0.3
        XCTAssertNotNil(s.layerIndex(.person))
        XCTAssertNotNil(s.layerIndex(.skin))
        s[.skin].highlights = -0.2
        s.faceIris = 0.4
        XCTAssertTrue(s.isAdjusted(.tool(.portrait), fresh: EditSettings()))
        XCTAssertTrue(s.listedMaskItems.isEmpty, "Portrait's layers aren't listed")
        XCTAssertEqual(s.maskItems.count, 1, "one People item of the two layers, unlisted")
        XCTAssertEqual(MaskRegion.person.title, "Person")
        XCTAssertEqual(MaskRegion.person.sliders, [.exposure, .contrast, .highlights, .shadows, .lensBlur])

        s.resetPortrait()
        XCTAssertFalse(s.isAdjusted(.tool(.portrait), fresh: EditSettings()))
        XCTAssertNotNil(s.layerIndex(.person), "the layers stay")
        s.setValue(.personExposure, 0.5, person: FaceKey(x: 0.5, y: 0.3, width: 0.1))
        XCTAssertTrue(s.isAdjusted(.tool(.portrait), fresh: EditSettings()), "one person's own value")
    }

    /// An older edit's People (the person and skin) opens as Portrait's Person and Skin, its
    /// version unchanged.
    func testOlderPeopleIsPortrait() throws {
        var s = EditSettings()
        s[.person] = .init(exposure: 0.3, contrast: 0.1)
        s[.skin] = .init(saturation: 0.04)
        XCTAssertLessThan(s.forStorage.version, EditSettings.portraitVersion)
        let back = try XCTUnwrap(EditSettings.decode(s.forStorage.encoded()))
        XCTAssertEqual(back[.person].exposure, 0.3)
        XCTAssertTrue(back.isAdjusted(.tool(.portrait), fresh: EditSettings()))
        XCTAssertTrue(back.listedMaskItems.isEmpty)
    }

    /// People in Masks is a mask like any other on the person mask: every mask's sliders, listed,
    /// inverted and duplicated as others are, in the people group, saved as 32, reading back.
    func testPeopleIsANormalMask() throws {
        var s = EditSettings()
        let id = s.addMaskItem(.people)
        XCTAssertNil(s.layerIndex(.person), "not Portrait's")
        XCTAssertEqual(s.listedMaskItems.map(\.id), [id])
        XCTAssertFalse(s.listedMaskItems[0].isPeople)
        XCTAssertEqual(MaskRegion.people.title, "People")
        XCTAssertEqual(MaskRegion.people.maskGroup, MaskRegion.person.maskGroup)
        XCTAssertTrue(MaskRegion.people.highlightsTuning == MaskRegion.person.highlightsTuning)
        XCTAssertFalse(MaskRegion.allCases.contains(.people), "measures nothing of its own")
        let ids = Set((MaskRegion.allCases + [.people]).map(Mask.regionID))
        XCTAssertEqual(ids.count, MaskRegion.allCases.count + 1, "its own fixed id")
        XCTAssertNotNil(s.duplicateLayer(id: id))
        s.toggleInverted(id: id)
        XCTAssertTrue(s.layers[0].inverted)

        // Even with nothing set: older apps don't know the region.
        XCTAssertEqual(s.forStorage.version, EditSettings.portraitVersion)
        s[layer: id].clarity = 0.3
        let back = try XCTUnwrap(EditSettings.decode(s.forStorage.encoded()))
        XCTAssertEqual(back.layers.first?.region, .people)
        XCTAssertEqual(back[layer: id].clarity, 0.3)

        // As a part of another mask (Sky less People) too.
        var t = EditSettings()
        let sky = t.addMaskItem(.sky)
        XCTAssertNotNil(t.addSelection(.people, mode: .subtract, toLayer: sky))
        XCTAssertEqual(t.forStorage.version, EditSettings.portraitVersion)
    }
}
