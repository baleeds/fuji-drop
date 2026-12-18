#if canImport(Vision)
import CoreImage
import Foundation
import XCTest
@testable import LightsmithKit

/// Each person's own Portrait values (docs/PER-PERSON-PLAN.md M2): the edit, its format, and the
/// render, on `PeopleSplitTests`' two people and one with no face.
final class PortraitPeopleTests: XCTestCase {
    private typealias Scene = PeopleSplitTests
    private let size = CGSize(width: Scene.size.w, height: Scene.size.h)
    private var leftKey: FaceKey { FaceKey(Scene.faces().faces[0], in: size) }
    private var rightKey: FaceKey { FaceKey(Scene.faces().faces[1], in: size) }

    // MARK: The edit

    func testAPersonFollowsAllUntilMoved() {
        var s = EditSettings()
        s.setValue(.personExposure, 0.5)
        XCTAssertEqual(s[.person].exposure, 0.5, "All is the People layer")
        XCTAssertEqual(s.value(.personExposure, person: rightKey), 0.5, "a person follows All")
        s.setValue(.personExposure, -0.3, person: rightKey)
        XCTAssertEqual(s.value(.personExposure, person: rightKey), -0.3)
        XCTAssertEqual(s.value(.personExposure), 0.5, "All is as it was")
        XCTAssertTrue(s.isAdjusted(.portraitControls([.personExposure], person: rightKey), fresh: EditSettings()))
        XCTAssertFalse(s.isAdjusted(.portraitControls([.personContrast], person: rightKey), fresh: EditSettings()), "only that slider")
        XCTAssertTrue(s.isAdjusted(.person(rightKey), fresh: EditSettings()))
        XCTAssertFalse(s.isAdjusted(.person(leftKey), fresh: EditSettings()))

        s.setValue(.personExposure, 1)
        XCTAssertEqual(s.value(.personExposure, person: leftKey), 1, "All moves everyone without their own")
        XCTAssertEqual(s.value(.personExposure, person: rightKey), -0.3, "but not an override")

        var reset = s
        reset.setValue(.personExposure, 1, person: rightKey)
        XCTAssertFalse(reset.isAdjusted(.portraitControls([.personExposure], person: rightKey), fresh: EditSettings()), "set back to All's: follows All again")

        s.setValue(.faceLips, 0.4, person: rightKey)
        s.clearOverride(.personExposure, person: rightKey)
        XCTAssertEqual(s.value(.personExposure, person: rightKey), 1, "follows All again")
        XCTAssertTrue(s.isAdjusted(.person(rightKey), fresh: EditSettings()), "Lips still its own")
        s.resetPortrait(person: rightKey)
        XCTAssertTrue(s.portraitPeople.isEmpty)

        s.setValue(.skinSaturation, 0.2, person: leftKey)
        s.resetPortrait()
        XCTAssertTrue(s.portraitPeople.isEmpty)
        XCTAssertEqual(s.value(.personExposure), 0)
    }

    /// A person's Person or Skin value makes the People layers (they render through them), and
    /// keeps them rendering with All at nothing.
    func testAPersonsValueKeepsThePeopleLayers() {
        var s = EditSettings()
        XCTAssertTrue(s.layers.isEmpty)
        s.setValue(.skinUniformity, 0.5, person: leftKey)
        XCTAssertNotNil(s.layerIndex(.person))
        XCTAssertNotNil(s.layerIndex(.skin))
        XCTAssertEqual(s.activeLayers.map(\.region), [.skin], "the Skin layer renders for the person")
        XCTAssertTrue(s.usesMasks)

        var faces = EditSettings()
        faces.setValue(.faceTeeth, 0.5, person: leftKey)
        XCTAssertTrue(faces.usesFaces, "Face Enhance renders for the person")
        XCTAssertEqual(faces.faceTeeth, 0)
    }

    /// Anyone's own value needs the faces measured (and so the split), even with All at nothing
    /// or All's own value set where theirs is 0; People's Reset in Masks takes them away.
    func testOwnValuesNeedFacesAndGoWithPeople() throws {
        var s = EditSettings()
        s.setValue(.personExposure, 1)
        s.setValue(.personExposure, 0, person: leftKey)
        XCTAssertTrue(s.needsFaceParts, "a person held at 0 under All's +1")
        var only = EditSettings()
        only.setValue(.personContrast, 0.4, person: rightKey)
        XCTAssertTrue(only.needsFaceParts)

        let people = try XCTUnwrap(only.maskItems.first(where: \.isPeople))
        only.resetMaskItem(people)
        XCTAssertTrue(only.portraitPeople.isEmpty, "People's Reset clears everyone's own values")
    }

    func testSavedOnlyWithPeopleOfTheirOwn() throws {
        var s = EditSettings()
        s.setValue(.personExposure, 0.5)
        let plain = try s.encoded()
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("portraitPeople"))
        XCTAssertLessThan(try XCTUnwrap(JSONDecoder().decode(EditSettings.self, from: plain)).version, 34)

        s.setValue(.personExposure, -0.5, person: rightKey)
        s.setValue(.faceIris, 0.7, person: rightKey)
        let data = try s.encoded()
        XCTAssertEqual(try JSONDecoder().decode(EditSettings.self, from: data).version, 34)
        XCTAssertEqual(try XCTUnwrap(EditSettings.decode(data)).portraitPeople, s.portraitPeople)

        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var people = try XCTUnwrap(json["portraitPeople"] as? [[String: Any]])
        var values = try XCTUnwrap(people[0]["values"] as? [String: Double])
        values["person.sparkle"] = 1
        people[0]["values"] = values
        json["portraitPeople"] = people
        let later = try XCTUnwrap(EditSettings.decode(JSONSerialization.data(withJSONObject: json)))
        XCTAssertEqual(later.portraitPeople[0].values, [.personExposure: -0.5, .faceIris: 0.7], "a newer app's slider left out")

        json["version"] = EditSettings.currentVersion + 1
        XCTAssertNil(EditSettings.decode(try JSONSerialization.data(withJSONObject: json)), "a newer app's edit")
    }

    /// People are found by their face: reordered or measured again a little apart, the same; a face
    /// elsewhere, no one; two people never take one face.
    func testPeopleAreFoundByTheirFaces() {
        var s = EditSettings()
        s.setValue(.faceLips, 1, person: rightKey)
        let faces = Scene.faces().faces
        XCTAssertEqual(s.portraitPeople(on: faces, in: size).keys.sorted(), [1])
        XCTAssertEqual(s.portraitPeople(on: Array(faces.reversed()), in: size).keys.sorted(), [0], "reordered")
        // The same photo measured at twice the size: the same place.
        let doubled = faces.map { f in
            FaceParts.Face(bounds: f.bounds.applying(CGAffineTransform(scaleX: 2, y: 2)), roll: 0, eyesOpen: 0.3, mouthOpen: 0,
                           points: f.points.map { CGPoint(x: $0.x * 2, y: $0.y * 2) })
        }
        XCTAssertEqual(s.portraitPeople(on: doubled, in: CGSize(width: size.width * 2, height: size.height * 2)).keys.sorted(), [1])
        let moved = FaceParts.Face(bounds: faces[1].bounds.offsetBy(dx: 40, dy: 0), roll: 0, eyesOpen: 0.3, mouthOpen: 0, points: [])
        XCTAssertTrue(s.portraitPeople(on: [moved], in: size).isEmpty, "a face elsewhere is no one's")

        var twins = s
        twins.portraitPeople.append(PortraitPerson(face: FaceKey(x: rightKey.x + 0.01, y: rightKey.y, width: rightKey.width),
                                                   values: [.faceTeeth: 1]))
        let matched = twins.portraitPeople(on: faces, in: size)
        XCTAssertEqual(matched.count, 1, "one face, one person")
        XCTAssertEqual(matched[1]?.values, [.faceLips: 1], "the nearer")
    }

    /// A paste takes All's values and leaves everyone's own on both sides as they were.
    func testOverridesNeverPaste() throws {
        var source = EditSettings()
        source.setValue(.personExposure, 0.4)
        source.setValue(.personExposure, -1, person: rightKey)
        var target = EditSettings()
        target.setValue(.faceLips, 0.6, person: leftKey)
        var choices = PasteChoices()
        for g in EditSettings.Group.allCases { choices[g] = g == .faces ? .fixed : .off }
        let out = try CopiedEdit(settings: source).applied(onto: PasteTarget(settings: target), choices: choices)
        XCTAssertEqual(out[.person].exposure, 0.4, "All's pasted")
        XCTAssertEqual(out.portraitPeople, target.portraitPeople, "the target's own kept, the source's not taken")
    }

    // MARK: Rendering

    private func masks(lips: Bool = false) throws -> EditMasks {
        let person = Scene.person()
        let people = PeopleMask(person: person, skin: person, personCoverage: 0.4, skinCoverage: 0.4, personTones: .empty)
        var faces = Scene.faces()
        if lips {
            // A mouth on each face.
            var values = [Float](repeating: 0, count: Scene.size.w * Scene.size.h)
            for f in faces.faces {
                for y in Int(f.bounds.midY + 4)..<Int(f.bounds.midY + 12) {
                    for x in Int(f.bounds.midX - 8)..<Int(f.bounds.midX + 8) { values[y * Scene.size.w + x] = 1 }
                }
            }
            faces = FaceParts(faces: faces.faces, masks: [.lips: EditRenderer.maskImage(values, width: Scene.size.w, height: Scene.size.h)])
        }
        // The person with no face has their instance mask (as Vision gives): no face's share holds
        // them. Without it they'd go to the nearest face (`PeopleSplitTests`).
        var instance = [Float](repeating: 0, count: Scene.size.w * Scene.size.h)
        let r = Scene.faceless
        for y in Int(r.minY)..<Int(r.maxY) { for x in Int(r.minX)..<Int(r.maxX) { instance[y * Scene.size.w + x] = 1 } }
        let split = try XCTUnwrap(PeopleSplit.measure(picture: try Scene.picture(), person: person, faces: faces,
                                                      found: PeopleFound(instances: [instance])))
        return EditMasks(people: people, scene: nil, sceneError: nil, faces: faces, split: split)
    }

    private func render(_ s: EditSettings, _ masks: EditMasks) throws -> CIImage {
        EditRenderer.finish(CIImage(cgImage: try Scene.picture()), settings: s, masks: masks)
    }

    private func pixel(_ image: CIImage, _ x: Int, _ y: Int) -> SIMD3<Float> {
        let p = EditRenderer.rgbaFloats(image, bounds: CGRect(x: x, y: Scene.size.h - 1 - y, width: 1, height: 1), colorSpace: nil)
        return SIMD3(p[0], p[1], p[2])
    }

    private func maxDifference(_ a: CIImage, _ b: CIImage) -> Float {
        let rect = CGRect(x: 0, y: 0, width: Scene.size.w, height: Scene.size.h)
        let p = EditRenderer.rgbaFloats(a, bounds: rect, colorSpace: nil), q = EditRenderer.rgbaFloats(b, bounds: rect, colorSpace: nil)
        return zip(p, q).map { abs($0 - $1) }.max() ?? .infinity
    }

    /// With no one's own values (or only ones equal to All's, or a face not in the photo), the
    /// render is exactly today's.
    func testNoOverridesRenderAsBefore() throws {
        let masks = try masks()
        var s = EditSettings()
        s.setValue(.personExposure, 0.5)
        s.setValue(.skinSaturation, 0.3)
        let before = try render(s, masks)
        var same = s
        same.setValue(.personExposure, 0.5, person: rightKey)
        XCTAssertEqual(try maxDifference(render(same, masks), before), 0, "a person's value equal to All's")
        var elsewhere = s
        elsewhere.setValue(.personExposure, -1, person: FaceKey(x: 0.9, y: 0.9, width: 0.05))
        XCTAssertEqual(try maxDifference(render(elsewhere, masks), before), 0, "a person whose face isn't found")
        var unsplit = masks
        unsplit.split = nil
        var own = s
        own.setValue(.personExposure, -1, person: rightKey)
        XCTAssertEqual(try maxDifference(render(own, unsplit), render(s, unsplit)), 0, "masks without the split: All alone")
    }

    /// An editor splits unsplit masks one at a time, drops a split measured for the photo before,
    /// and stops asking once people couldn't be split.
    func testSplitMeasuringOneAtATime() throws {
        let masks = try masks()
        var unsplit = masks
        unsplit.split = nil
        var measuring = SplitMeasuring()
        XCTAssertNil(measuring.start(unsplit, wanted: false), "not wanted")
        XCTAssertNil(measuring.start(masks, wanted: true), "split already")
        let first = try XCTUnwrap(measuring.start(unsplit, wanted: true))
        XCTAssertNil(measuring.start(unsplit, wanted: true), "one at a time")
        XCTAssertNotNil(measuring.finish(masks, ticket: first.ticket, into: unsplit)?.split)

        let stale = try XCTUnwrap(measuring.start(unsplit, wanted: true))
        measuring.reset()
        XCTAssertNil(measuring.finish(masks, ticket: stale.ticket, into: unsplit), "the photo changed")

        let failing = try XCTUnwrap(measuring.start(unsplit, wanted: true))
        XCTAssertNil(measuring.finish(unsplit, ticket: failing.ticket, into: unsplit))
        XCTAssertTrue(measuring.failed)
        XCTAssertNil(measuring.start(unsplit, wanted: true), "failed: not asked again")
        measuring.reset()
        XCTAssertFalse(measuring.failed)
    }

    /// One person's Exposure brightens them and no one else: not the other face's person, not the
    /// person with no face.
    func testOnePersonsExposureIsTheirsAlone() throws {
        let masks = try masks()
        let before = try render(EditSettings(), masks)
        var s = EditSettings()
        s.setValue(.personExposure, 1, person: rightKey)
        let after = try render(s, masks)
        XCTAssertGreaterThan(pixel(after, 160, 100).sum(), pixel(before, 160, 100).sum() * 1.3, "the right face's person")
        XCTAssertEqual(pixel(after, 60, 100).sum(), pixel(before, 60, 100).sum(), accuracy: 0.01, "the left face's")
        XCTAssertEqual(pixel(after, 260, 100).sum(), pixel(before, 260, 100).sum(), accuracy: 0.01, "no face's")
        XCTAssertEqual(pixel(after, 5, 5).sum(), pixel(before, 5, 5).sum(), accuracy: 0.001, "the background")

        // All's Exposure on top moves the others; the right person keeps their own.
        s.setValue(.personExposure, -1)
        let both = try render(s, masks)
        XCTAssertLessThan(pixel(both, 60, 100).sum(), pixel(before, 60, 100).sum() * 0.8, "All moves the left face's person")
        XCTAssertLessThan(pixel(both, 260, 100).sum(), pixel(before, 260, 100).sum() * 0.8, "and the person with no face")
        XCTAssertEqual(pixel(both, 160, 100).sum(), pixel(after, 160, 100).sum(), accuracy: pixel(after, 160, 100).sum() * 0.05,
                       "not the right face's")
    }

    /// A person's own Face Enhance amount is theirs alone.
    func testOnePersonsLipsAreTheirsAlone() throws {
        let masks = try masks(lips: true)
        let before = try render(EditSettings(), masks)
        var s = EditSettings()
        s.setValue(.faceLips, 1, person: leftKey)
        let after = try render(s, masks)
        let left = masks.faces!.faces[0].bounds, right = masks.faces!.faces[1].bounds
        func chroma(_ p: SIMD3<Float>) -> Float { p.max() - p.min() }
        XCTAssertGreaterThan(chroma(pixel(after, Int(left.midX), Int(left.midY + 8))),
                             chroma(pixel(before, Int(left.midX), Int(left.midY + 8))) + 0.01, "the left face's lips")
        XCTAssertEqual(chroma(pixel(after, Int(right.midX), Int(right.midY + 8))),
                       chroma(pixel(before, Int(right.midX), Int(right.midY + 8))), accuracy: 0.002, "not the right face's")
    }
}
#endif
