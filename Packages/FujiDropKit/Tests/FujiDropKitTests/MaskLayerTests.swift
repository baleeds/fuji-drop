import CoreImage
import XCTest
@testable import FujiDropKit

/// Mask layers in the edit (docs/MASKS-PLAN.md M3): old edits open with one layer per region,
/// layers save and load, and a layer renders inside its mask, inverted when it says so.
final class MaskLayerTests: XCTestCase {
    /// A version-16 edit: Sky, Background and People, and a region at no change.
    private let old16 = Data(#"{"version":16,"sky":{"exposure":-0.5},"greenery":{},"background":{"saturation":0.2},"peopleExposure":0.3}"#.utf8)

    func testOldEditsOpenWithOneLayerPerRegionInUse() throws {
        let s = try XCTUnwrap(EditSettings.decode(old16))
        XCTAssertEqual(s.layers.map(\.region), [.sky, .background, .person, .skin], "in the old render order; People with its skin")
        XCTAssertEqual(s.layers[1].mask.kind, .subject, "Background is the Subject…")
        XCTAssertTrue(s.layers[1].inverted, "…inverted")
        XCTAssertEqual(s.layers.map(\.mask.version), [nil, nil, nil, nil], "on the current masks")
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
        s[.water].warmth = 0.2
        XCTAssertEqual(s.forStorage.version, EditSettings.layersVersion)
    }

    /// A layer on a mask kind this app doesn't know (a newer app's) doesn't stop the edit
    /// decoding; the edit is a newer app's, so it isn't written back, even saved as version 17.
    func testANewerAppsLayerIsSkipped() throws {
        let json = #"{"version":17,"stock":"standard","layers":[{"id":"6D61736B-0000-4000-8000-000000000001","mask":{"kind":"clouds","version":1},"inverted":false,"adjustments":{"exposure":1}},{"id":"6D61736B-0000-4000-8000-000000000002","mask":{"kind":"sky","version":2},"inverted":false,"adjustments":{"exposure":-1}}]}"#
        let s = try JSONDecoder().decode(EditSettings.self, from: Data(json.utf8))
        XCTAssertEqual(s.layers.map(\.mask), [AutoMaskRef(.sky, version: 2)])
        XCTAssertTrue(s.hasUnreadableLayers)
        XCTAssertTrue(s.isFromNewerApp)
        XCTAssertNil(EditSettings.decode(Data(json.utf8)), "not opened for editing")
    }

    /// An old edit with only Face Enhance: People is there, so its sliders can be reached.
    func testOldFaceEnhanceOnlyEditsGetPeople() throws {
        let s = try XCTUnwrap(EditSettings.decode(Data(#"{"version":16,"faceSkin":0.5}"#.utf8)))
        XCTAssertEqual(s.layers.map(\.region), [.person, .skin])
        XCTAssertEqual(s.maskItems.count, 1)
        XCTAssertTrue(s.isAdjusted(s.maskItems[0]))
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
        XCTAssertEqual(s.layers.map(\.region), [.sky, .windows, .subject], "placed in region order")
        s.layers[0].name = "Top"
        s[.sky] = .init()
        XCTAssertEqual(s.layers.map(\.region), [.sky, .windows, .subject], "back to no change, the layer stays (named, say)")
        XCTAssertEqual(s.masksInUse, [.windows, .subject], "and changes nothing")
        s.removeLayer(id: s.layers[0].id)
        s[.skin].hue = 0.2
        XCTAssertEqual(s.layers.map(\.region), [.windows, .subject, .person, .skin], "People: the person and their skin")
        s[.skin] = .init()
        XCTAssertEqual(s.layers.count, 4, "People stays")
        s.removeLayer(id: s.layers[2].id)
        XCTAssertEqual(s.layers.map(\.region), [.windows, .subject])
        s.addLayer(.skin)
        s.addLayer(.person)
        XCTAssertEqual(s.layers.map(\.region), [.windows, .subject, .person, .skin], "one People")
        s.removeLayer(id: s.layers[3].id)
        XCTAssertEqual(s.layers.map(\.region), [.windows, .subject], "removed together")
        // A Subject layer inverted is the Background; adding the Subject again gets a new id.
        s.layers[1].inverted = true
        let i = s.addLayer(.subject)
        XCTAssertEqual(s.layers.map(\.region), [.windows, .background, .subject])
        XCTAssertNotEqual(s.layers[i].id, s.layers[1].id)
    }

    func testTitles() {
        var sky = MaskLayer(.sky)
        XCTAssertEqual(sky.title, "Sky")
        sky.inverted = true
        XCTAssertEqual(sky.title, "Sky (Inverted)")
        XCTAssertEqual(MaskLayer(.background).title, "Background")
        sky.name = "Not the sky"
        XCTAssertEqual(sky.title, "Not the sky")
        XCTAssertEqual(MaskLayer(.person).title, "People")
    }

    func testItemsGroupPeopleAndMoveTogether() {
        var s = EditSettings()
        s.addLayer(.sky)
        s.addLayer(.person)
        s.addLayer(.background)
        XCTAssertEqual(s.maskItems.map(\.title), ["Sky", "Background", "People"])
        XCTAssertEqual(s.maskItems[2].layers.map(\.region), [.person, .skin])
        s.moveMaskItems(fromOffsets: [2], toOffset: 0)
        XCTAssertEqual(s.layers.map(\.region), [.person, .skin, .sky, .background], "People's skin moves with it")
        s.moveMaskItems(fromOffsets: [0], toOffset: 3)
        XCTAssertEqual(s.layers.map(\.region), [.sky, .background, .person, .skin])
        let copy = s.duplicateLayer(id: s.layers[0].id)
        XCTAssertEqual(s.layers[1].id, copy)
        XCTAssertNil(s.duplicateLayer(id: s.layers[3].id), "one People")
        s.layers[0].adjustments.exposure = 1
        s.faceEyes = 0.5
        XCTAssertTrue(s.isAdjusted(s.maskItems[0]))
        XCTAssertTrue(s.isAdjusted(s.maskItems[3]), "Face Enhance is People's")
        s.resetMaskItem(s.maskItems[3])
        XCTAssertEqual(s.faceEyes, 0)
        XCTAssertEqual(s.layers.count, 5, "reset keeps the layers")
    }

    /// M3's check: a layered edit (an inverted Subject, two Sky layers, People, an inverted Sky)
    /// on saved masks renders the same pixels in the editor (`PhotoEngine`) and in export
    /// (`EditRenderer.render`, as `RecipeRender` does) from the same decode.
    func testEditorAndExportRenderLayersAlike() throws {
        guard let url = AutoReference.selectedRAFs.first else { throw XCTSkip("Set FUJIDROP_TEST_RAF.") }
        let source = try EditRenderer.Source(url: url)
        let measured = try PhotoReading(reference: source).masks
        let (measurements, files) = try XCTUnwrap(PhotoMeasurements.make(measured, of: source, device: "a"))
        let saved = try XCTUnwrap(measurements.masks(files: { files[$0] }))
        var s = EditSettings.unedited(source)
        s[.background] = .init(exposure: -0.4, clarity: -0.3)
        s[.sky] = .init(exposure: -0.5, saturation: 0.2)
        s.layers.append(MaskLayer(id: UUID(), mask: AutoMaskRef(.sky), adjustments: .init(warmth: 0.3)))
        s.layers.append(MaskLayer(id: UUID(), mask: AutoMaskRef(.sky), inverted: true, adjustments: .init(texture: 0.3)))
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
        s.layers = [MaskLayer(mask: AutoMaskRef(.subject), inverted: true, adjustments: .init(exposure: 1))]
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
        two.layers = [MaskLayer(.subject, adjustments: .init(exposure: 0.5)),
                      MaskLayer(id: UUID(), mask: AutoMaskRef(.subject), adjustments: .init(exposure: 0.5))]
        var once = EditSettings()
        once.layers = [MaskLayer(.subject, adjustments: .init(exposure: 1))]
        let a = band(EditRenderer.finish(picture, settings: two, masks: m), from: 0, to: 0.2)
        let b = band(EditRenderer.finish(picture, settings: once, masks: m), from: 0, to: 0.2)
        XCTAssertEqual(a / b, 1, accuracy: 0.02, "half a stop twice is a stop")
    }
}
