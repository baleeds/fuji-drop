import CoreImage
import XCTest
@testable import LightsmithKit

/// Mask layers in the edit (docs/MASKS-PLAN.md M3): old edits open with one layer per region,
/// layers save and load, and a layer renders inside its mask, inverted when it says so.
final class MaskTests: XCTestCase {
    /// A version-16 edit: Sky, Background and People, and a region at no change.
    private let old16 = Data(#"{"version":16,"sky":{"exposure":-0.5},"greenery":{},"background":{"saturation":0.2},"peopleExposure":0.3}"#.utf8)

    func testOldEditsOpenWithOneLayerPerRegionInUse() throws {
        let s = try XCTUnwrap(EditSettings.decode(old16))
        XCTAssertEqual(s.layers.map(\.region), [.sky, .background, .person, .skin], "in the old render order; People with its skin")
        XCTAssertEqual(s.layers[1].kind, .subject, "Background is the Subject…")
        XCTAssertTrue(s.layers[1].inverted, "…inverted")
        XCTAssertEqual(s.layers.map { $0.selections[0].autoMask?.version }, [nil, nil, nil, nil], "on the current masks")
        XCTAssertEqual(s[.sky].exposure, -0.5)
        XCTAssertEqual(s[.background].saturation, 0.2)
        XCTAssertEqual(s[.person].exposure, 0.3)
        XCTAssertTrue(s[.skin].isIdentity)
        XCTAssertEqual(s.masksInUse, [.sky, .background, .person], "the skin layer changes nothing")
        XCTAssertEqual(EditSettings.decode(old16), s, "the same layers every time it's decoded")
        XCTAssertEqual(s.version, EditSettings.currentVersion)
        let saved = try s.encoded()
        XCTAssertEqual(s.forStorage.version, EditSettings.layersVersion, "saved with layers, older apps leave it alone")
        XCTAssertEqual(EditSettings.decode(saved), s)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("peopleExposure"), "the old keys aren't written")
    }

    func testEditsWithoutMasksSaveAsBefore() throws {
        var s = EditSettings()
        s.exposure = 0.5
        XCTAssertLessThan(s.forStorage.version, EditSettings.layersVersion)
        s[.water].saturation = 0.2
        XCTAssertEqual(s.forStorage.version, EditSettings.layersVersion)
    }

    /// A layer on a mask kind this app doesn't know (a newer app's) doesn't stop the edit
    /// decoding; the edit is a newer app's, so it isn't written back, even saved as version 17.
    func testANewerAppsLayerIsSkipped() throws {
        let json = #"{"version":17,"stock":"standard","layers":[{"id":"6D61736B-0000-4000-8000-000000000001","mask":{"kind":"clouds","version":1},"inverted":false,"adjustments":{"exposure":1}},{"id":"6D61736B-0000-4000-8000-000000000002","mask":{"kind":"sky","version":2},"inverted":false,"adjustments":{"exposure":-1}}]}"#
        let s = try JSONDecoder().decode(EditSettings.self, from: Data(json.utf8))
        XCTAssertEqual(s.layers.map { $0.selections[0].autoMask }, [AutoMaskRef(.sky, version: 2)])
        XCTAssertTrue(s.hasUnreadableLayers)
        XCTAssertTrue(s.isFromNewerApp)
        XCTAssertNil(EditSettings.decode(Data(json.utf8)), "not opened for editing")
    }

    /// An old edit with only Face Enhance: People is there, so its sliders can be reached.
    func testOldFaceEnhanceOnlyEditsGetPeople() throws {
        let s = try XCTUnwrap(EditSettings.decode(Data(#"{"version":16,"faceSkin":0.5}"#.utf8)))
        XCTAssertEqual(s.layers.map(\.region), [.person, .skin])
        XCTAssertEqual(s.maskItems.count, 1)
        XCTAssertTrue(s.isAdjusted(.mask(s.maskItems[0].id), fresh: EditSettings()))
        XCTAssertEqual(EditSettings.decode(Data(#"{"version":16,"faceSkin":0.5}"#.utf8)), s, "the same every time")
    }

    /// Auto's regions leave an inverted layer alone: an inverted Sky adjusts everything but the
    /// sky, so Auto's sky recipe goes on a Sky layer of its own.
    func testRegionsSkipInvertedLayers() {
        var s = EditSettings()
        _ = s.addMaskItem(.sky)
        s.layers[0].inverted = true
        s.layers[0].adjustments.exposure = 0.3
        s[.sky].exposure = -0.5
        XCTAssertEqual(s.layers.count, 2)
        XCTAssertEqual(s.layers[0].adjustments.exposure, 0.3, "the inverted layer is as the user left it")
        XCTAssertEqual(s[.sky].exposure, -0.5)
        XCTAssertFalse(s.layers[1].inverted)
    }

    /// People's person and skin go together: Invert doesn't apply to it.
    func testPeopleDoesNotInvert() throws {
        var s = EditSettings()
        _ = s.addMaskItem(.person)
        let item = try XCTUnwrap(s.maskItems.first)
        s.toggleInverted(id: item.id)
        XCTAssertFalse(s.layers.contains(where: \.inverted))
    }

    func testRegionsAddAndRemoveLayers() {
        var s = EditSettings()
        s[.sky].exposure = 1
        s[.subject].clarity = 0.2
        s[.windows].exposure = -1
        XCTAssertEqual(s.layers.map(\.region), [.subject, .sky, .windows], "placed in the tool's order")
        s.layers[1].name = "Top"
        s[.sky] = .init()
        XCTAssertEqual(s.layers.map(\.region), [.subject, .sky, .windows], "back to no change, the layer stays (named, say)")
        XCTAssertEqual(s.masksInUse, [.subject, .windows], "and changes nothing")
        s.removeLayer(id: s.layers[1].id)
        s[.skin].saturation = 0.2
        XCTAssertEqual(s.layers.map(\.region), [.person, .skin, .subject, .windows], "People: the person and their skin")
        s[.skin] = .init()
        XCTAssertEqual(s.layers.count, 4, "People stays")
        s.removeLayer(id: s.layers[0].id)
        XCTAssertEqual(s.layers.map(\.region), [.subject, .windows])
        s.addLayer(.skin)
        s.addLayer(.person)
        XCTAssertEqual(s.layers.map(\.region), [.person, .skin, .subject, .windows], "one People")
        s.removeLayer(id: s.layers[1].id)
        XCTAssertEqual(s.layers.map(\.region), [.subject, .windows], "removed together")
        // A Subject layer inverted is the Background; adding the Subject again gets a new id.
        s.layers[0].inverted = true
        let i = s.addLayer(.subject)
        XCTAssertEqual(s.layers.map(\.region), [.subject, .background, .windows])
        XCTAssertNotEqual(s.layers[i].id, s.layers[1].id)
    }

    func testTitles() {
        var sky = Mask(.sky)
        XCTAssertEqual(sky.title, "Sky")
        sky.inverted = true
        XCTAssertEqual(sky.title, "Sky (Inverted)")
        XCTAssertEqual(Mask(.background).title, "Background")
        sky.name = "Not the sky"
        XCTAssertEqual(sky.title, "Not the sky")
        XCTAssertEqual(Mask(.person).title, "Person", "Portrait's")
        XCTAssertEqual(Mask(.people).title, "People")
    }

    func testItemsGroupPeopleInTheOrderAdded() {
        var s = EditSettings()
        // Auto's way (by region): the tool's order whatever order they come in.
        s.addLayer(.sky)
        s.addLayer(.person)
        s.addLayer(.background)
        XCTAssertEqual(s.layers.map(\.region), [.person, .skin, .background, .sky], "the tool's order")
        // The +: after the rest.
        s.addMaskItem(.windows)
        XCTAssertEqual(s.maskItems.map(\.title), ["Person", "Background", "Sky", "Windows"], "render order")
        XCTAssertEqual(s.maskItems[0].layers.map(\.region), [.person, .skin])
        s.layers.removeLast()
        let copy = s.duplicateLayer(id: s.layers[3].id)
        XCTAssertEqual(s.layers[4].id, copy)
        XCTAssertNil(s.duplicateLayer(id: s.layers[0].id), "one People")
        s.layers[3].adjustments.exposure = 1
        s.faceEyes = 0.5
        XCTAssertEqual(s.maskItems.map(\.title), ["Person", "Background", "Sky", "Sky"], "a duplicate after its original")
        XCTAssertTrue(s.isAdjusted(.mask(s.maskItems[2].id), fresh: EditSettings()))
        XCTAssertTrue(s.isAdjusted(.mask(s.maskItems[0].id), fresh: EditSettings()), "Face Enhance is People's")
        s.resetMaskItem(s.maskItems[0])
        XCTAssertEqual(s.faceEyes, 0)
        XCTAssertEqual(s.layers.count, 5, "reset keeps the layers")
    }

    func testAutoAddsAfterDrawnMasks() {
        var s = EditSettings()
        s.addMaskItem(.water)
        s.addMaskItem(.linearGradient)
        s[.water].exposure = 0.2
        s[.sky].exposure = -0.3
        s[.greenery].saturation = 0.1
        XCTAssertEqual(s.layers.map(\.region), [.water, .linearGradient, .sky, .greenery],
                       "Auto's after the gradient added first, in the tool order")
    }

    func testPlusAddsPeopleAfterTheRest() {
        var s = EditSettings()
        s.addMaskItem(.sky)
        let id = s.addMaskItem(.person)
        XCTAssertEqual(s.layers.map(\.region), [.sky, .person, .skin])
        XCTAssertEqual(s.maskItems.map(\.title), ["Sky", "Person"])
        XCTAssertEqual(s.addMaskItem(.person), id, "one People")
    }

    /// M3's check: a layered edit (an inverted Subject, two Sky layers, People, an inverted Sky)
    /// on saved masks renders the same pixels in the editor (`PhotoEngine`) and in export
    /// (`EditRenderer.render`, as `RecipeRender` does) from the same decode.
    func testEditorAndExportRenderLayersAlike() throws {
        guard let url = AutoReference.selectedRAFs.first else { throw XCTSkip("Set LIGHTSMITH_TEST_RAF.") }
        let source = try EditRenderer.Source(url: url)
        let measured = try PhotoReading(reference: source).masks
        let (measurements, files) = try XCTUnwrap(PhotoMeasurements.make(measured, of: source, device: "a"))
        let saved = try XCTUnwrap(measurements.masks(files: { files[$0] }))
        var s = EditSettings.unedited(source)
        s[.background] = .init(exposure: -0.4, clarity: -0.3)
        s[.sky] = .init(exposure: -0.5, saturation: 0.2)
        s.layers.append(Mask(id: UUID(), mask: AutoMaskRef(.sky), adjustments: .init(temperature: 0.3)))
        s.layers.append(Mask(id: UUID(), mask: AutoMaskRef(.sky), inverted: true, adjustments: .init(texture: 0.3)))
        s[.person].exposure = 0.3
        s.faceSkin = 0.4

        // The editor renders from the decode it holds (`PhotoReading.decoded`); export from the
        // same decode.
        let reading = PhotoReading(source, baseExposure: s.baseExposure)
        let engine = PhotoEngine(reading: reading)
        func compare(_ t: EditSettings, _ label: String) throws -> Int {
            let editor = try XCTUnwrap(engine.render(.init(settings: t, masks: saved, scopes: false, interactive: false))).image
            let export = try XCTUnwrap(EditRenderer.cgImage(try EditRenderer.render(source, decoded: reading.decoded, settings: t,
                                                                                    analysis: reading.analysis, masks: saved)))
            XCTAssertEqual([editor.width, editor.height], [export.width, export.height])
            let rect = CGRect(x: 0, y: 0, width: editor.width, height: editor.height)
            let a = RenderCostProbeTests.draw(CIImage(cgImage: editor), rect), b = RenderCostProbeTests.draw(CIImage(cgImage: export), rect)
            let differing = zip(a, b).filter { $0 != $1 }.count
            print("EDITOR vs EXPORT \(label) \(url.lastPathComponent) \(editor.width)×\(editor.height): \(differing) of \(a.count) bytes differ, at most \(zip(a, b).map { abs(Int($0) - Int($1)) }.max() ?? 0)")
            return differing
        }
        XCTAssertEqual(try compare(EditSettings.unedited(source), "unedited"), 0)
        XCTAssertEqual(try compare(s, "layers"), 0, "pixel-equal")
        // Lens Blur (docs/BOKEH-PLAN.md): its defocus map measured over each one's own decode.
        var blurred = s
        blurred[.background].lensBlur = 0.7
        XCTAssertEqual(try compare(blurred, "lens blur"), 0, "pixel-equal")
    }

    // MARK: Rendering

    private let w = 64, h = 32

    /// A subject on the left quarter.
    private func subjectMasks() -> EditMasks {
        let values = (0..<(w * h)).map { Float($0 % w < w / 4 ? 1 : 0) }
        var m = EditMasks(people: nil, scene: nil, sceneError: nil)
        m.subject = SubjectMask(subject: EditRenderer.lumaImage(values, width: w, height: h), coverage: 0.25,
                                subjectTones: .empty, backgroundTones: .empty)
        return m
    }

    private var picture: CIImage {
        CIImage(color: CIColor(red: 0.18, green: 0.18, blue: 0.18, alpha: 1, colorSpace: EditRenderer.linearSRGB)!)
            .cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
    }

    /// Mean luminance of a column band, 0…1 of the width.
    private func band(_ image: CIImage, from a: Double, to b: Double) -> Float {
        let rect = CGRect(x: Double(w) * a, y: 4, width: Double(w) * (b - a), height: Double(h - 8))
        let px = EditRenderer.rgbaFloats(image, bounds: rect, colorSpace: EditRenderer.linearSRGB)
        var sum: Float = 0
        for i in stride(from: 0, to: px.count, by: 4) { sum += px[i + 1] }
        return sum / Float(px.count / 4)
    }

    func testAnInvertedLayerActsOutsideItsMask() throws {
        let m = subjectMasks()
        let plain = EditRenderer.finish(picture, settings: EditSettings())
        var s = EditSettings()
        s.layers = [Mask(mask: AutoMaskRef(.subject), inverted: true, adjustments: .init(exposure: 1))]
        let edited = EditRenderer.finish(picture, settings: s, masks: m)
        XCTAssertEqual(band(edited, from: 0, to: 0.2) / band(plain, from: 0, to: 0.2), 1, accuracy: 0.03, "the subject untouched")
        XCTAssertGreaterThan(band(edited, from: 0.4, to: 1) / band(plain, from: 0.4, to: 1), 1.3, "the rest brighter")
        XCTAssertEqual(m.coverage(s.layers[0]) ?? 0, 0.75, accuracy: 1e-9)
        // The same as the Background region.
        var background = EditSettings()
        background[.background].exposure = 1
        XCTAssertEqual(band(EditRenderer.finish(picture, settings: background, masks: m), from: 0.4, to: 1),
                       band(edited, from: 0.4, to: 1), accuracy: 1e-5)
    }

    /// Two layers on one mask both apply, the second on the first's result.
    func testTwoLayersOnOneMask() throws {
        let m = subjectMasks()
        var two = EditSettings()
        two.layers = [Mask(.subject, adjustments: .init(exposure: 0.5)),
                      Mask(id: UUID(), mask: AutoMaskRef(.subject), adjustments: .init(exposure: 0.5))]
        var once = EditSettings()
        once.layers = [Mask(.subject, adjustments: .init(exposure: 1))]
        let a = band(EditRenderer.finish(picture, settings: two, masks: m), from: 0, to: 0.2)
        let b = band(EditRenderer.finish(picture, settings: once, masks: m), from: 0, to: 0.2)
        XCTAssertEqual(a / b, 1, accuracy: 0.02, "half a stop twice is a stop")
    }

    // MARK: Steps

    /// Choke and Feather (version 18) save with the layer, and only edits that use them are saved
    /// as 18; a layer without them writes no steps.
    func testStepsSaveAndLoad() throws {
        var s = EditSettings()
        s[.sky].exposure = -0.5
        XCTAssertEqual(s.forStorage.version, EditSettings.layersVersion)
        XCTAssertFalse(String(decoding: try s.encoded(), as: UTF8.self).contains("steps"))
        let id = s.layers[0].id
        s[steps: id, selection: id].choke = 0.4
        s[steps: id, selection: id].feather = 0.25
        XCTAssertEqual(s.forStorage.version, 18)
        let saved = try s.encoded()
        XCTAssertTrue(String(decoding: saved, as: UTF8.self).contains(#""steps":{"choke":0.4,"feather":0.25}"#))
        XCTAssertEqual(EditSettings.decode(saved)?.layers[0].steps, MaskSteps(choke: 0.4, feather: 0.25))
        s[steps: id, selection: id] = MaskSteps()
        XCTAssertEqual(s.forStorage.version, EditSettings.layersVersion, "back at none")
        // Reset clears them with the sliders; a layer that changes nothing doesn't save as 18.
        s[steps: id, selection: id].feather = 0.5
        s.resetMaskItem(try XCTUnwrap(s.maskItems.first))
        XCTAssertEqual(s.layers[0].steps, MaskSteps())
        s[steps: id, selection: id].feather = 0.5
        XCTAssertLessThan(s.forStorage.version, 18, "steps on a layer with no adjustments")
    }

    /// A subject on the left quarter of a 400 × 200 picture.
    private func wideSubject() -> (EditMasks, CIImage) {
        let (w, h) = (400, 200)
        var m = EditMasks(people: nil, scene: nil, sceneError: nil)
        m.subject = SubjectMask(subject: EditRenderer.lumaImage((0..<(w * h)).map { Float($0 % w < 100 ? 1 : 0) }, width: w, height: h),
                                coverage: 0.25, subjectTones: .empty, backgroundTones: .empty)
        let guide = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        return (m, guide)
    }

    /// The mask's values along the middle row, x 0…399.
    private func row(_ mask: CIImage) -> [Float] {
        let px = EditRenderer.rgbaFloats(mask, bounds: CGRect(x: 0, y: 100, width: 400, height: 1), colorSpace: nil)
        return stride(from: 0, to: px.count, by: 4).map { px[$0] }
    }

    /// Choke grows (+) or shrinks (−) the mask by up to 1.5 % of the long edge (6 px of 400);
    /// Feather softens its edge; the Background grows where the Subject shrinks.
    func testChokeAndFeather() throws {
        let (m, guide) = wideSubject()
        let resolver = EditRenderer.MaskResolver(masks: m, guide: guide)
        func layer(_ steps: MaskSteps, background: Bool = false) throws -> [Float] {
            var l = Mask(background ? .background : .subject)
            l.steps = steps
            return row(try XCTUnwrap(resolver.mask(l)))
        }
        let plain = try layer(MaskSteps())
        XCTAssertEqual([plain[98], plain[101]], [1, 0])
        let grown = try layer(MaskSteps(choke: 1))
        XCTAssertEqual([grown[104], grown[107]], [1, 0], "6 px wider")
        let shrunk = try layer(MaskSteps(choke: -1))
        XCTAssertEqual([shrunk[92], shrunk[95]], [1, 0], "6 px narrower")
        let soft = try layer(MaskSteps(feather: 1))
        XCTAssertEqual(soft[99] + soft[100], 1, accuracy: 0.05, "centred on the edge")
        XCTAssertGreaterThan(soft[95], 0.8)
        XCTAssertLessThan(soft[95], 0.99, "a soft edge (sigma 4 px)")
        XCTAssertEqual(soft[50], 1, accuracy: 0.001)
        let background = try layer(MaskSteps(choke: 1), background: true)
        XCTAssertEqual([background[92], background[95]], [0, 1], "the Background grown into the Subject")
    }

    /// A scene region grown by Choke doesn't take in the people in front of it: they're taken
    /// out after its steps.
    func testAGrownRegionLeavesThePeopleOut() throws {
        let (w, h) = (400, 200)
        let sky = EditRenderer.lumaImage((0..<(w * h)).map { Float($0 / w >= 100 ? 1 : 0) }, width: w, height: h)
        let person = EditRenderer.lumaImage((0..<(w * h)).map { i in Float((i % w) < 50 && i / w < 98 ? 1 : 0) }, width: w, height: h)
        let grid = EditRenderer.lumaImage([Float](repeating: 1, count: 96 * 64), width: 96, height: 64)
        var m = EditMasks(people: PeopleMask(person: person, skin: person, personCoverage: 0.1, skinCoverage: 0.1, personTones: .empty),
                          scene: SceneMask(maps: [.sky: grid], coverage: [.sky: 0.5], confident: [.sky: 0.9], tones: [:], inferenceSeconds: 0),
                          sceneError: nil)
        m.baked[.sky] = sky
        let guide = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        var l = Mask(.sky)
        l.steps.choke = 1
        let grown = try XCTUnwrap(EditRenderer.MaskResolver(masks: m, guide: guide).mask(l))
        let px = EditRenderer.rgbaFloats(grown, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: nil)
        func at(_ x: Int, _ y: Int) -> Float { px[(y * w + x) * 4] }
        XCTAssertEqual(at(200, 96), 1, "grown down 6 px")
        XCTAssertEqual(at(20, 96), 0, "but not over the person")
    }
}
