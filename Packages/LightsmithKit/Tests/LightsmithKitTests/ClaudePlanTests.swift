import CoreGraphics
import Foundation
import XCTest
@testable import LightsmithKit

/// Claude's changes to masks and people (docs/CLAUDE-TOOLS-PLAN.md): the order a plan is made in,
/// the cleanup (a person set to All's value follows All), cards left out, and masks added.
final class ClaudePlanTests: XCTestCase {
    private let boy = FaceKey(x: 0.72, y: 0.6, width: 0.06)
    private let girl = FaceKey(x: 0.28, y: 0.6, width: 0.07)

    private func person(_ n: Int, _ face: FaceKey, _ c: PortraitControl, _ v: Double) -> TargetedChange {
        TargetedChange(.person(number: n, face: face), control: EditControls.portrait(c, person: face), value: v, portrait: c)
    }

    private func all(_ c: PortraitControl, _ v: Double) -> TargetedChange {
        TargetedChange(.portraitAll, control: EditControls.portrait(c, person: nil), value: v, portrait: c)
    }

    func testAPersonSetToAllsFinalValueFollowsAll() {
        var s = EditSettings()
        s.setValue(.skinUniformity, 0.4, person: boy)
        // The person's change comes first as asked, but is made after All's.
        let plan = ClaudePlan([person(3, boy, .skinUniformity, 0.2), all(.skinUniformity, 0.2)])
        let (made, rows) = plan.apply(to: s)
        XCTAssertNil(made.person(boy), "their own value equal to All's isn't kept")
        XCTAssertEqual(made.value(.skinUniformity, person: boy), 0.2, accuracy: 1e-9)
        let row = rows.first { $0.card == .person(number: 3, face: boy) }
        XCTAssertEqual(row?.followsAll, true)
        XCTAssertEqual(row?.change?.from ?? 0, 0.4, accuracy: 1e-9)

        // All's card left out: the person's value is theirs again.
        let without = plan.apply(to: s, excluding: [.portraitAll])
        XCTAssertEqual(without.settings.value(.skinUniformity), 0, accuracy: 1e-9)
        XCTAssertEqual(without.settings.value(.skinUniformity, person: boy), 0.2, accuracy: 1e-9)
        XCTAssertEqual(without.rows.first?.isOwn, true)
        XCTAssertEqual(without.rows.count, 1)
    }

    func testALeftOutCardStillShowsItsRows() {
        let plan = ClaudePlan([all(.personExposure, 0.3), person(2, girl, .personExposure, 0.6)])
        let rows = plan.rows(on: EditSettings(), excluding: [.portraitAll])
        XCTAssertEqual(rows.map(\.card), [.portraitAll, .person(number: 2, face: girl)], "in the cards' order")
        XCTAssertEqual(rows[0].change?.to ?? 0, 0.3, accuracy: 1e-9, "as if put back")
    }

    func testAChangeThatEndsWhereItStartedIsDropped() {
        var s = EditSettings()
        s.exposure = 0.5
        let plan = ClaudePlan([TargetedChange(.section(.light), control: .exposure, value: 0.5),
                               TargetedChange(.section(.light), control: .contrast, value: 0.2)])
        XCTAssertEqual(plan.apply(to: s).rows.map { $0.change?.name }, ["Contrast"])
    }

    func testARegionsLayerIsAddedByItsChange() {
        let plan = ClaudePlan([TargetedChange(.region(.sky), control: EditControls.mask(.highlights, region: .sky), value: -0.35)])
        let (made, rows) = plan.apply(to: EditSettings())
        XCTAssertNotNil(made.layerIndex(.sky))
        XCTAssertEqual(made[.sky].highlights, -0.35, accuracy: 1e-9)
        XCTAssertEqual(rows.first?.addsMask, true)
        XCTAssertNil(plan.apply(to: EditSettings(), excluding: [.region(.sky)]).settings.layerIndex(.sky), "left out, no mask")

        // With the layer there already, it's adjusted, not added.
        let again = plan.apply(to: made)
        XCTAssertEqual(made.layers.count, again.settings.layers.count)
    }

    func testALayerIsAdjustedByItsID() {
        var s = EditSettings()
        let i = s.addLayer(.subject)
        let id = s.layers[i].id
        let plan = ClaudePlan([TargetedChange(.layer(id), control: EditControls.mask(.exposure, region: .subject, layer: id), value: 9)])
        let (made, rows) = plan.apply(to: s)
        XCTAssertEqual(made.layers[i].adjustments.exposure, MaskRegion.subject.exposureRange.upperBound, accuracy: 1e-9, "kept to its range")
        XCTAssertEqual(rows.first?.change?.clamped, true)
    }

    func testCardsGoWholeMasksAllThenPeople() {
        let plan = ClaudePlan([
            person(3, boy, .personExposure, 0.4),
            TargetedChange(.region(.sky), control: EditControls.mask(.saturation, region: .sky), value: 0.1),
            all(.faceSkin, 0.2),
            person(2, girl, .faceEyeWhites, 0.3),
            TargetedChange(.section(.colour), control: .vibrance, value: 0.1),
            TargetedChange(.section(.light), control: .exposure, value: 0.1),
        ])
        XCTAssertEqual(plan.cards, [.section(.light), .section(.colour), .region(.sky), .portraitAll,
                                    .person(number: 2, face: girl), .person(number: 3, face: boy)])
    }

    func testDeduplicatedKeepsTheLastValue() {
        let changes = ClaudePlan([person(3, boy, .personExposure, 0.2), all(.personExposure, 0.1),
                                  person(3, boy, .personExposure, 0.4)]).changes
        XCTAssertEqual(changes.count, 2)
        XCTAssertEqual(changes[0].value, 0.4)
    }

    func testNames() {
        XCTAssertEqual(EditControls.portraitControl(named: "shine"), .skinHighlights)
        XCTAssertEqual(EditControls.portraitControl(named: "Smooth Skin"), .faceSkin)
        XCTAssertEqual(EditControls.portraitControl(named: "Exposure"), .personExposure)
        XCTAssertEqual(ClaudeMasks.region(named: "sky"), .sky)
        XCTAssertEqual(ClaudeMasks.region(named: "People"), .people)
        XCTAssertNil(ClaudeMasks.region(named: "Person"), "Portrait's: set through a person")
        XCTAssertEqual(EditControls.portraitNames.count, PortraitControl.allCases.count, "every name its own")
    }

    func testResolvesWhereEachChangeApplies() throws {
        var s = EditSettings()
        let sky = s.addLayer(.sky)
        let skyID = s.layers[sky].id
        let asked = try ClaudePlan.parse([
            "changes": [
                ["name": "Exposure", "value": 0.2],
                ["name": "Smooth Skin", "value": 0.3],
                ["name": "Smooth Skin", "person": "all", "value": 0.4],
                ["name": "Highlights", "mask": "sky", "value": -0.3],
                ["name": "Saturation", "mask": .string(skyID.uuidString), "value": 0.1],
            ],
        ])
        let plan = try ClaudePlan.resolve(asked, settings: s, masks: Self.withPeople(faces: Self.oneFace), masksFinding: false,
                                          faces: [], source: nil)
        XCTAssertEqual(plan.cards, [.section(.light), .layer(skyID), .portraitAll], "Sky by name is its layer; Face Enhance is All's")
        XCTAssertEqual(plan.changes.filter { $0.card == .portraitAll }.map(\.value), [0.4], "one value for one slider")
    }

    func testRefusesBeforeAndAfterTheOwnerIsAsked() throws {
        XCTAssertThrowsError(try ClaudePlan.parse(["changes": [["name": "Sparkle", "value": 1]]]))
        XCTAssertThrowsError(try ClaudePlan.parse(["changes": [["name": "Exposure", "value": 1, "mask": "Sky", "person": 1]]]))
        XCTAssertThrowsError(try ClaudePlan.parse(["changes": [["name": "Smooth Skin", "value": 1, "mask": "Sky"]]]), "not a mask's slider")
        XCTAssertThrowsError(try ClaudePlan.parse(["changes": [["name": "Exposure", "value": 1, "person": 0]]]))

        let resolve = { (changes: JSONValue) in
            try ClaudePlan.resolve(try ClaudePlan.parse(["changes": changes]), settings: EditSettings(), masks: nil, masksFinding: false,
                                   faces: [], source: nil)
        }
        XCTAssertThrowsError(try resolve([["name": "Exposure", "person": 2, "value": 0.3]]), "no one to number")
        XCTAssertThrowsError(try resolve([["name": "Exposure", "mask": "Sky", "value": 0.3]]), "Sky not found")
        XCTAssertThrowsError(try resolve([["name": "Exposure", "mask": "Person", "value": 0.3]]), "Portrait's, not a mask")
    }

    func testListsMasksAndRegionsToAdd() {
        var s = EditSettings()
        s[.sky].exposure = -0.4
        guard case .object(let o) = ClaudeMasks.describe(s, masks: nil), case .array(let layers)? = o["layers"],
              case .object(let sky)? = layers.first else { return XCTFail() }
        XCTAssertEqual(sky["title"], "Sky")
        guard case .array(let sliders)? = sky["sliders"] else { return XCTFail() }
        XCTAssertTrue(sliders.contains { $0["name"] == "Exposure" && $0["value"] == JSONValue.rounded(-0.4) })
    }

    func testLabelsDrawOnClaudesCopy() {
        let ctx = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.2, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        let plain = ctx.makeImage()!
        let labelled = MCPImages.labelled(plain, people: [(number: 3, square: CGRect(x: 0.6, y: 0.4, width: 0.1, height: 0.13))], region: nil)
        XCTAssertEqual(labelled.width, 400)
        XCTAssertNotEqual(LocalFiles.jpegData(labelled), LocalFiles.jpegData(plain), "a tag was drawn")
    }

    /// Masks with a person found (everyone, the whole picture), nothing else.
    static func withPeople(split: PeopleSplit? = nil, faces: FaceParts? = nil) -> EditMasks {
        let whole = EditRenderer.lumaImage([Float](repeating: 1, count: 16), width: 4, height: 4)
        var m = EditMasks(people: PeopleMask(person: whole, skin: whole, personCoverage: 1, skinCoverage: 1, personTones: .empty),
                          scene: nil, sceneError: nil)
        (m.split, m.faces) = (split, faces)
        return m
    }

    static let oneFace = FaceParts(faces: [FaceParts.Face(bounds: CGRect(x: 1, y: 1, width: 2, height: 2), roll: 0, eyesOpen: 0.3,
                                                          mouthOpen: 0, points: [])], masks: [:])

    /// Face Enhance needs faces, Person's sliders people: each refused without its own.
    func testFaceEnhanceNeedsFacesNotPeople() throws {
        func resolve(_ name: String, _ masks: EditMasks) throws -> ClaudePlan {
            try ClaudePlan.resolve(try ClaudePlan.parse(["changes": [["name": .string(name), "person": "all", "value": 0.3]]]),
                                   settings: EditSettings(), masks: masks, masksFinding: false, faces: [], source: nil)
        }
        var facesOnly = EditMasks(people: nil, scene: nil, sceneError: nil)
        facesOnly.faces = Self.oneFace
        XCTAssertNoThrow(try resolve("Under Eyes", facesOnly), "faces without a person mask")
        XCTAssertThrowsError(try resolve("Exposure", facesOnly), "Person's Exposure needs people")
        XCTAssertThrowsError(try resolve("Under Eyes", Self.withPeople()), "people without faces")
    }

    /// `by` on a slider the stock starts adds to the stock's value.
    func testByAddsAfterTheStock() throws {
        guard let film = StockLibrary.all.first(where: { ($0.header.effects?.grain ?? 0) > 0 }) else {
            throw XCTSkip("No stock with grain in this build's bundle")
        }
        var s = EditSettings()
        (s.stock, s.grain) = (StockLibrary.standardID, 0)
        let plan = try ClaudePlan.resolve(try ClaudePlan.parse(["changes": [["name": "Grain", "by": 0.05]]]), stock: film.name,
                                          stocks: [.stock(film.id)], settings: s, masks: nil, masksFinding: false, faces: [], source: nil)
        XCTAssertEqual(plan.apply(to: s).settings.grain, (film.header.effects?.grain ?? 0) + 0.05, accuracy: 1e-9)
    }

    /// A change that would show nothing is refused, not shown as made: masks still being found,
    /// none found, people who can't be told apart.
    func testRefusesChangesThatWouldDoNothing() throws {
        var s = EditSettings()
        let sky = s.addLayer(.sky)
        let skyID = s.layers[sky].id.uuidString
        let face = PortraitFace(index: 0, key: FaceKey(x: 0.5, y: 0.4, width: 0.1), square: CGRect(x: 0.4, y: 0.3, width: 0.2, height: 0.2),
                                hasOverrides: false)
        func resolve(_ changes: JSONValue, masks: EditMasks?, finding: Bool = false, faces: [PortraitFace] = []) throws -> ClaudePlan {
            try ClaudePlan.resolve(try ClaudePlan.parse(["changes": changes]), settings: s, masks: masks, masksFinding: finding,
                                   faces: faces, source: nil)
        }
        let onSky: JSONValue = [["name": "Exposure", "mask": .string(skyID), "value": 0.3]]
        XCTAssertThrowsError(try resolve(onSky, masks: nil, finding: true), "still being found") { e in
            XCTAssertTrue((e as? MCPToolError)?.message.contains("still being found") == true)
        }
        XCTAssertThrowsError(try resolve(onSky, masks: nil), "couldn't be found")
        XCTAssertNoThrow(try resolve(onSky, masks: Self.withPeople()))
        XCTAssertThrowsError(try resolve([["name": "Exposure", "person": "all", "value": 0.3]],
                                         masks: EditMasks(people: nil, scene: nil, sceneError: nil)), "no people")
        XCTAssertThrowsError(try resolve([["name": "Exposure", "person": 1, "value": 0.3]], masks: Self.withPeople(), faces: [face]),
                             "no split: Person 1's values wouldn't render") { e in
            XCTAssertTrue((e as? MCPToolError)?.message.contains("couldn't tell its people apart") == true, "\(e)")
        }
        // Only drawn: renders without the found masks.
        var drawn = EditSettings()
        drawn.layers.append(Mask(gradient: .standard(.radialGradient)))
        let drawnID = drawn.layers[0].id.uuidString
        XCTAssertNoThrow(try ClaudePlan.resolve(try ClaudePlan.parse(["changes": [["name": "Exposure", "mask": .string(drawnID), "value": 0.3]]]),
                                                settings: drawn, masks: nil, masksFinding: false, faces: [], source: nil))
    }

    func testByAddsToTheValueAsItIs() throws {
        var s = EditSettings()
        s.exposure = 0.25
        let asked = try ClaudePlan.parse(["changes": [["name": "Exposure", "by": 0.1]]])
        let plan = try ClaudePlan.resolve(asked, settings: s, masks: nil, masksFinding: false, faces: [], source: nil)
        XCTAssertEqual(plan.changes[0].value, 0.35, accuracy: 1e-9)
        XCTAssertThrowsError(try ClaudePlan.parse(["changes": [["name": "Exposure", "by": 0.1, "value": 0.2]]]), "not both")
        XCTAssertThrowsError(try ClaudePlan.parse(["changes": [["name": "Exposure"]]]), "one of them")
    }

    /// The stock's own row first, then every slider it moved (its grain, halation, Intensity),
    /// then what was asked; left out, none of it.
    func testStockListsWhatItMoves() throws {
        guard let film = StockLibrary.all.first(where: { ($0.header.effects?.grain ?? 0) > 0 }) else {
            throw XCTSkip("No stock with grain in this build's bundle")
        }
        var s = EditSettings()
        (s.stock, s.grain) = (StockLibrary.standardID, 0)
        let stocks = StockLibrary.all.map { StockChoice.stock($0.id) }
        let asked = try ClaudePlan.parse(["changes": [["name": "Exposure", "value": 0.2]]])
        let plan = try ClaudePlan.resolve(asked, stock: film.name.uppercased(), stocks: stocks, settings: s, masks: nil,
                                          masksFinding: false, faces: [], source: nil)
        XCTAssertEqual(plan.cards, [.stock, .section(.light)])
        let (made, rows) = plan.apply(to: s)
        XCTAssertEqual(made.stock, film.id)
        XCTAssertEqual(rows.first?.choice?.to, film.name)
        XCTAssertTrue(rows.contains { $0.withStock && $0.change?.name == "Grain" }, "the stock's grain is listed")
        XCTAssertEqual(plan.apply(to: s, excluding: [.stock]).settings.stock, StockLibrary.standardID)
        XCTAssertThrowsError(try ClaudeStocks.choice(named: "Kodachrome 2000", among: stocks))
        XCTAssertEqual(try ClaudePlan.parse(["stock": "Classic"]).count, 0, "changes may be left out")
    }

    func testCropByAspectAndRectangle() throws {
        let size = CGSize(width: 6000, height: 4000)
        let portrait = try XCTUnwrap(AskedCrop.parse(["aspect": "4:5"])).crop(pictureSize: size)
        XCTAssertEqual(portrait.width * size.width / (portrait.height * size.height), 0.8, accuracy: 1e-6)
        XCTAssertEqual(portrait.height, 1, accuracy: 1e-9, "as large as fits")
        XCTAssertEqual(portrait.x + portrait.width / 2, 0.5, accuracy: 1e-9, "centred")
        XCTAssertEqual(ClaudeCrop.describe(portrait, pictureSize: size), "3200×4000 (4:5)")

        let square = try XCTUnwrap(AskedCrop.parse(["x": 0.8, "y": 0, "width": 0.4, "height": 0.6, "aspect": "1:1"]))
            .crop(pictureSize: size)
        XCTAssertLessThanOrEqual(square.x + square.width, 1 + 1e-9, "kept inside the picture")
        XCTAssertEqual(square.width * size.width, square.height * size.height, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(AskedCrop.parse("none")).crop(pictureSize: size), .full)
        XCTAssertThrowsError(try AskedCrop.parse(["aspect": "wide"]))
        XCTAssertThrowsError(try AskedCrop.parse(["x": 0.1]), "a whole rectangle")

        var s = EditSettings()
        let plan = ClaudePlan([], crop: portrait, pictureSize: size)
        let (made, rows) = plan.apply(to: s)
        XCTAssertEqual(made.shownCrop.width, portrait.width, accuracy: 1e-9)
        XCTAssertEqual(rows.map { $0.choice?.from }, ["Whole picture, 6000×4000"])
        s.shownCrop = portrait
        XCTAssertTrue(plan.apply(to: s).rows.isEmpty, "already cropped so: nothing to show")
    }
}

private extension ClaudePlan.Row {
    var choice: (from: String, to: String)? {
        if case .choice(let from, let to) = value { return (from, to) }
        return nil
    }
}
