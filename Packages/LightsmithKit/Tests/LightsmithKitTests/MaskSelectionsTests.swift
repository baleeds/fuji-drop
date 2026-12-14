import CoreImage
import XCTest
@testable import LightsmithKit

/// Masks of several selections (docs/MASKS-PLAN.md M5): a mask of one selection saves as before,
/// one of several saves as version 20 and loads back, and the selections combine in order (added,
/// subtracted, intersected; inverted ones too), held like the masks they're made of.
final class MaskSelectionsTests: XCTestCase {
    func testOneSelectionSavesAsBefore() throws {
        var s = EditSettings()
        s[.sky].exposure = -0.5
        let json = String(decoding: try s.encoded(), as: UTF8.self)
        XCTAssertFalse(json.contains("selections"))
        XCTAssertTrue(json.contains(#""mask":{"kind":"sky"}"#))
        XCTAssertEqual(s.forStorage.version, EditSettings.layersVersion)
        XCTAssertEqual(s.layers[0].selections.map(\.id), [s.layers[0].id], "the first selection is the layer's own")
    }

    func testSelectionsSaveAndLoad() throws {
        var s = EditSettings()
        s[.sky].exposure = -0.5
        let id = s.layers[0].id
        let added = try XCTUnwrap(s.addSelection(.subject, mode: .subtract, toLayer: id))
        s[steps: id, selection: added].choke = 0.5
        XCTAssertEqual(s.forStorage.version, EditSettings.maskSelectionsVersion)
        XCTAssertEqual(s.maskVersions, [:])
        let saved = try s.encoded()
        let json = String(decoding: saved, as: UTF8.self)
        XCTAssertTrue(json.contains(#""mode":"subtract""#))
        XCTAssertTrue(json.contains(#""mask":{"kind":"sky"}"#), "the first selection where it was")
        let loaded = try XCTUnwrap(EditSettings.decode(saved))
        XCTAssertEqual(loaded, s)
        XCTAssertEqual(loaded.layers[0].selections.map(\.region), [.sky, .subject])
        XCTAssertEqual(loaded.layers[0].selections[1].steps.choke, 0.5)
        XCTAssertTrue(loaded.usesSubject, "the Subject is measured for it")
        XCTAssertNil(EditMasks.unmeasured.coverage(loaded.layers[0]), "unmeasured together")

        s.removeSelection(id: added, fromLayer: id)
        XCTAssertEqual(s.forStorage.version, EditSettings.layersVersion, "back to one")
        s.removeSelection(id: id, fromLayer: id)
        XCTAssertEqual(s.layers[0].selections.count, 1, "the first stays")
    }

    func testPeopleTakeNoSelections() {
        var s = EditSettings()
        s[.person].exposure = 0.3
        XCTAssertNil(s.addSelection(.sky, mode: .add, toLayer: s.layers[0].id))
        s[.sky].exposure = -0.5
        let sky = try! XCTUnwrap(s.layerIndex(.sky))
        XCTAssertNil(s.addSelection(.skin, mode: .add, toLayer: s.layers[sky].id))
        XCTAssertNotNil(s.addSelection(.person, mode: .subtract, toLayer: s.layers[sky].id))
    }

    func testVersionsPinEverySelection() throws {
        var s = EditSettings()
        s[.sky].exposure = -0.5
        s.addSelection(.subject, mode: .subtract, toLayer: s.layers[0].id)
        let pinned = s.pinningMasks(["scene.sky": 2, "subject": 3])
        XCTAssertEqual(pinned.layers[0].selections.map(\.autoMask?.version), [2, 3])
        XCTAssertEqual(pinned.maskVersions, ["scene.sky": 2, "subject": 3])
        XCTAssertEqual(pinned.unpinningMasks(["subject"]).layers[0].selections.map(\.autoMask?.version), [2, nil])
    }

    func testDuplicatesGetTheirOwnSelectionIDs() throws {
        var s = EditSettings()
        s[.sky].exposure = -0.5
        s.addSelection(.subject, mode: .subtract, toLayer: s.layers[0].id)
        let copy = try XCTUnwrap(s.duplicateLayer(id: s.layers[0].id))
        let ids = s.layers.flatMap { $0.selections.map(\.id) }
        XCTAssertEqual(Set(ids).count, 4)
        XCTAssertEqual(s.layers[1].selections[0].id, copy)
    }

    /// Sky over x 50…199 of a 400 × 200 picture, the Subject over x 0…99.
    private func skyAndSubject() -> (EditMasks, CIImage) {
        let (w, h) = (400, 200)
        let sky = EditRenderer.lumaImage((0..<(w * h)).map { i in Float((50..<200).contains(i % w) ? 1 : 0) }, width: w, height: h)
        let grid = EditRenderer.lumaImage([Float](repeating: 1, count: 96 * 64), width: 96, height: 64)
        var m = EditMasks(people: nil, scene: SceneMask(maps: [.sky: grid], coverage: [.sky: 0.4], confident: [.sky: 0.9], tones: [:], inferenceSeconds: 0),
                          sceneError: nil)
        m.baked[.sky] = sky
        m.subject = SubjectMask(subject: EditRenderer.lumaImage((0..<(w * h)).map { Float($0 % w < 100 ? 1 : 0) }, width: w, height: h),
                                coverage: 0.25, subjectTones: .empty, backgroundTones: .empty)
        let guide = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        return (m, guide)
    }

    /// The mask at x = 20, 75, 150 and 250 on the middle row.
    private func samples(_ mask: CIImage) -> [Float] {
        let px = EditRenderer.rgbaFloats(mask, bounds: CGRect(x: 0, y: 100, width: 400, height: 1), colorSpace: nil)
        return [20, 75, 150, 250].map { px[$0 * 4] }
    }

    func testSelectionsCombine() throws {
        let (m, guide) = skyAndSubject()
        let resolver = EditRenderer.MaskResolver(masks: m, guide: guide)
        func sky(_ mode: MaskSelection.Mode, _ region: MaskRegion = .subject, invertFirst: Bool = false) throws -> [Float] {
            var l = Mask(.sky)
            l.inverted = invertFirst
            l.addSelection(region, mode: mode)
            return samples(try XCTUnwrap(resolver.mask(l)))
        }
        XCTAssertEqual(samples(try XCTUnwrap(resolver.mask(Mask(.sky)))), [0, 1, 1, 0])
        XCTAssertEqual(try sky(.add), [1, 1, 1, 0], "Sky and the Subject")
        XCTAssertEqual(try sky(.subtract), [0, 0, 1, 0], "Sky less the Subject")
        XCTAssertEqual(try sky(.intersect), [0, 1, 0, 0], "only where both are")
        XCTAssertEqual(try sky(.subtract, .background), [0, 1, 0, 0], "Sky less the Background: Sky within the Subject")
        XCTAssertEqual(try sky(.add, invertFirst: true), [1, 1, 0, 1], "everything but the sky, and the Subject")
    }

    /// A later selection not in the photo is empty, still inverted and joined as it says: an
    /// intersect with it leaves nothing, an inverted one added takes everything (no water here).
    func testAMissingSelectionIsEmpty() throws {
        let (m, guide) = skyAndSubject()
        let resolver = EditRenderer.MaskResolver(masks: m, guide: guide)
        var l = Mask(.sky)
        let water = l.addSelection(.water, mode: .add)
        XCTAssertEqual(samples(try XCTUnwrap(resolver.mask(l))), [0, 1, 1, 0], "added: the sky alone")
        l.selections[1].mode = .intersect
        XCTAssertEqual(samples(try XCTUnwrap(resolver.mask(l))), [0, 0, 0, 0], "only where both are: nowhere")
        l.selections[1].mode = .add
        l.selections[l.selectionIndex(id: water)!].inverted = true
        XCTAssertEqual(samples(try XCTUnwrap(resolver.mask(l))), [1, 1, 1, 1], "everything that isn't water")
        // Held all the same.
        let held = HeldMaps(rect: guide.extent)
        let a = EditRenderer.$heldMaps.withValue(held) { EditRenderer.MaskResolver(masks: m, guide: guide).mask(l) }
        let b = EditRenderer.$heldMaps.withValue(held) { EditRenderer.MaskResolver(masks: m, guide: guide).mask(l) }
        XCTAssertTrue(try XCTUnwrap(a) === XCTUnwrap(b))
    }

    /// Auto (the region subscript) leaves a mask that combines others alone: it makes its own.
    func testAutoLeavesCombinedMasksAlone() throws {
        var s = EditSettings()
        s[.sky].exposure = 0.5
        let mine = s.layers[0].id
        s.addSelection(.buildings, mode: .subtract, toLayer: mine)
        XCTAssertNil(s.layerIndex(.sky))
        XCTAssertEqual(s[.sky].exposure, 0, "not mine")
        s[.sky].exposure = -0.3
        XCTAssertEqual(s.layers.count, 2)
        XCTAssertEqual(s[layer: mine].exposure, 0.5, "mine untouched")
        XCTAssertEqual(s[.sky].exposure, -0.3)
        // A combined mask's tones aren't its first selection's alone: the default pivot.
        var m = EditMasks.unmeasured
        m.subject = SubjectMask(subject: EditRenderer.lumaImage([1], width: 1, height: 1), coverage: 1,
                                subjectTones: RegionTones(midtone: 0.7), backgroundTones: .empty)
        var subject = Mask(.subject)
        XCTAssertEqual(m.tones(subject).midtone, 0.7)
        subject.addSelection(.sky, mode: .subtract)
        XCTAssertEqual(m.tones(subject).midtone, RegionTones.empty.midtone)
    }

    /// The combination is held like the masks it's made of: a second render makes nothing, an
    /// inverted selection included; a new mode makes it again.
    func testCombinedMasksAreHeld() throws {
        let (m, guide) = skyAndSubject()
        let held = HeldMaps(rect: guide.extent)
        var l = Mask(.sky)
        let added = l.addSelection(.subject, mode: .add)
        l.selections[1].inverted = true
        func resolve() -> CIImage? {
            EditRenderer.$heldMaps.withValue(held) { EditRenderer.MaskResolver(masks: m, guide: guide).mask(l) }
        }
        let first = try XCTUnwrap(resolve())
        let made = held.made
        XCTAssertGreaterThan(made, 0)
        XCTAssertTrue(try XCTUnwrap(resolve()) === first)
        XCTAssertEqual(held.made, made)
        l.selections[l.selectionIndex(id: added)!].mode = .subtract
        XCTAssertEqual(samples(try XCTUnwrap(resolve())), [0, 1, 0, 0], "Sky less what isn't the Subject")
        XCTAssertEqual(held.made, made + 1)
    }
}
