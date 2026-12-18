import CoreImage
import XCTest
@testable import LightsmithKit

/// Gradients (docs/MASKS-PLAN.md M5 step 2): a linear one full at its start and gone at its
/// end, a radial one full inside and gone outside, both eased; saved as version 20 and loaded
/// back; usable as a mask's own selection or added to another; held on their parameters; and
/// their handles land where they're drawn through a crop, straighten and quarter turn.
final class MaskGradientTests: XCTestCase {
    private let guide = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 400, height: 200))
    private let masks = EditMasks.unmeasured

    /// The mask's value at normalized (x, y), top-left origin.
    private func value(_ mask: CIImage, _ x: Double, _ y: Double) -> Float {
        let e = mask.extent
        let px = EditRenderer.rgbaFloats(mask, bounds: CGRect(x: (e.minX + x * e.width).rounded(.down),
                                                             y: (e.maxY - y * e.height).rounded(.down) - 1, width: 1, height: 1),
                                         colorSpace: nil)
        return px[0]
    }

    func testLinearGoesFromStartToEnd() {
        let g = MaskGradient.linear(GradientLine(start: CGPoint(x: 0.5, y: 0.2), end: CGPoint(x: 0.5, y: 0.6)))
        let image = g.image(in: guide.extent)
        XCTAssertEqual(value(image, 0.5, 0.05), 1, accuracy: 0.01, "full before the start")
        XCTAssertEqual(value(image, 0.5, 0.21), 1, accuracy: 0.02)
        XCTAssertEqual(value(image, 0.1, 0.4), 0.5, accuracy: 0.05, "half way, anywhere across")
        XCTAssertEqual(value(image, 0.5, 0.6), 0, accuracy: 0.02)
        XCTAssertEqual(value(image, 0.5, 0.9), 0, accuracy: 0.01, "gone past the end")
        let ys = stride(from: 0.2, through: 0.6, by: 0.05).map { value(image, 0.5, $0) }
        XCTAssertEqual(ys, ys.sorted(by: >), "falls all the way")
    }

    func testRadialIsFullInsideAndRound() {
        // A circle of radius 0.25 of the long edge (100 px) round the centre, feathered half way.
        let g = MaskGradient.radial(GradientEllipse(center: CGPoint(x: 0.5, y: 0.5), radii: CGSize(width: 0.25, height: 0.25), feather: 0.5))
        let image = g.image(in: guide.extent)
        XCTAssertEqual(value(image, 0.5, 0.5), 1, accuracy: 0.01)
        XCTAssertEqual(value(image, 0.5 + 40.0 / 400, 0.5), 1, accuracy: 0.02, "inside the inner half")
        XCTAssertEqual(value(image, 0.5 + 105.0 / 400, 0.5), 0, accuracy: 0.02, "outside")
        // 75 px out: half way through the feather, the same to the side and down (round in pixels).
        let side = value(image, 0.5 + 75.0 / 400, 0.5), down = value(image, 0.5, 0.5 + 75.0 / 200)
        XCTAssertEqual(side, 0.5, accuracy: 0.08)
        XCTAssertEqual(side, down, accuracy: 0.03)
    }

    func testRadialTurns() {
        // Long along 45° clockwise (down-right on screen), short across it.
        let g = MaskGradient.radial(GradientEllipse(center: CGPoint(x: 0.5, y: 0.5), radii: CGSize(width: 0.3, height: 0.05),
                                                    angle: .pi / 4, feather: 0.2))
        let image = g.image(in: guide.extent)
        let d = 60.0  // px along each diagonal
        XCTAssertGreaterThan(value(image, 0.5 + d / 400, 0.5 + d / 200), 0.9, "down-right: along it")
        XCTAssertLessThan(value(image, 0.5 + d / 400, 0.5 - d / 200), 0.1, "up-right: across it")
    }

    func testGradientMaskSavesAndLoads() throws {
        var s = EditSettings()
        let id = s.addMaskItem(.linearGradient)
        s[layer: id].exposure = -1
        let i = try XCTUnwrap(s.layerIndex(id: id))
        XCTAssertEqual(s.layers[i].region, .linearGradient)
        XCTAssertEqual(s.layers[i].title, "Linear Gradient")
        XCTAssertNotEqual(id, Mask.regionID(.sky), "a new id, not a region's")
        XCTAssertEqual(s.forStorage.version, EditSettings.drawnStopsVersion, "its Exposure blended in stops")
        s[layer: id].exposure = 0
        XCTAssertEqual(s.forStorage.version, EditSettings.maskSelectionsVersion)
        s[layer: id].exposure = -1
        let sky = s.addLayer(.sky)
        s.layers[sky].adjustments.exposure = -0.5
        let radial = try XCTUnwrap(s.addSelection(.radialGradient, mode: .subtract, toLayer: s.layers[sky].id))
        s[gradient: s.layers[sky].id, selection: radial] = .radial(GradientEllipse(center: CGPoint(x: 0.3, y: 0.2), radii: CGSize(width: 0.1, height: 0.2)))
        let saved = try s.encoded()
        let json = String(decoding: saved, as: UTF8.self)
        XCTAssertFalse(json.contains(#""kind":"linear""#), "a gradient isn't an auto mask")
        XCTAssertTrue(json.contains(#""gradient":{"linear""#))
        let loaded = try XCTUnwrap(EditSettings.decode(saved))
        XCTAssertEqual(loaded, s)
        XCTAssertFalse(loaded.hasUnreadableLayers)
        XCTAssertEqual(loaded.layers.first { $0.id == s.layers[sky].id }?.selections.map(\.region), [.sky, .radialGradient])
        XCTAssertEqual(loaded.maskVersions, [:], "gradients aren't versioned")
        // A gradient can't be set to the other kind through the subscript.
        s[gradient: id, selection: id] = .standard(.radialGradient)
        XCTAssertEqual(s[gradient: id, selection: id]?.region, .linearGradient)
    }

    /// Version 35: a mask with a part made by hand blends its tone in stops (a ramp's half way
    /// darkens by half the stops); an edit from 34 or earlier keeps blending in light, saved again
    /// as it was.
    func testDrawnMasksBlendInStops() throws {
        var s = EditSettings()
        let id = s.addMaskItem(.linearGradient)
        let sky = s.layers[s.addLayer(.greenery)].id
        _ = try XCTUnwrap(s.addSelection(.brush, mode: .add, toLayer: sky))
        let plain = s.layers[s.addLayer(.water)].id
        for layer in [id, sky, plain] { s[layer: layer].exposure = -2 }
        func stops(_ s: EditSettings, _ layer: UUID) -> Bool { s.blendsInStops(s.layers[s.layerIndex(id: layer)!]) }
        XCTAssertTrue(stops(s, id))
        XCTAssertTrue(stops(s, sky), "a found mask with a brush added")
        XCTAssertFalse(stops(s, plain), "a found mask alone, as before")
        XCTAssertEqual(s.forStorage.version, EditSettings.drawnStopsVersion)
        XCTAssertEqual(try XCTUnwrap(EditSettings.decode(try s.encoded())), s)

        // The same edit as version 34 saved it: no flag, in light.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: try s.forStorage.encoded()) as? [String: Any])
        json["version"] = 34
        json["drawnLightBlend"] = nil
        let old = try XCTUnwrap(EditSettings.decode(try JSONSerialization.data(withJSONObject: json)))
        XCTAssertTrue(old.drawnLightBlend)
        XCTAssertFalse(stops(old, id))
        XCTAssertLessThan(old.forStorage.version, EditSettings.drawnStopsVersion)
        XCTAssertTrue(try XCTUnwrap(EditSettings.decode(try old.encoded())).drawnLightBlend, "kept when saved again")
    }

    func testResolvesAndCombines() throws {
        let resolver = EditRenderer.MaskResolver(masks: masks, guide: guide)
        var l = Mask(gradient: .linear(GradientLine(start: CGPoint(x: 0.5, y: 0), end: CGPoint(x: 0.5, y: 0.5))))
        let top = try XCTUnwrap(resolver.mask(l))
        XCTAssertEqual(value(top, 0.5, 0.01), 1, accuracy: 0.02)
        XCTAssertEqual(value(top, 0.5, 0.75), 0, accuracy: 0.01)
        l.inverted = true
        XCTAssertEqual(value(try XCTUnwrap(resolver.mask(l)), 0.5, 0.75), 1, accuracy: 0.01, "inverted")
        l.inverted = false
        // And a radial one round the bottom right added to it.
        l.addSelection(MaskSelection(source: .gradient(.radial(GradientEllipse(center: CGPoint(x: 0.9, y: 0.9), radii: CGSize(width: 0.05, height: 0.05), feather: 0)))),
                       mode: .add)
        let both = try XCTUnwrap(resolver.mask(l))
        XCTAssertEqual(value(both, 0.9, 0.9), 1, accuracy: 0.02)
        XCTAssertEqual(value(both, 0.5, 0.75), 0, accuracy: 0.01)
    }

    /// A mask of gradients only needs nothing measured, and renders without the photo's masks;
    /// one with a found mask in it still needs them.
    func testNeedsNothingMeasured() throws {
        var s = EditSettings()
        let id = s.addMaskItem(.linearGradient)
        s[gradient: id, selection: id] = .linear(GradientLine(start: CGPoint(x: 0.5, y: 0), end: CGPoint(x: 0.5, y: 0.5)))
        s[layer: id].exposure = -1
        XCTAssertTrue(s.usesMasks)
        XCTAssertFalse(s.needsMasks, "nothing to measure")
        let light = CIImage(color: CIColor(red: 0.18, green: 0.18, blue: 0.18, alpha: 1, colorSpace: EditRenderer.linearSRGB)!)
            .cropped(to: guide.extent)
        let plain = EditRenderer.finish(light, settings: EditSettings(), analysis: nil, masks: nil)
        let drawn = EditRenderer.finish(light, settings: s, analysis: nil, masks: nil)
        XCTAssertLessThan(value(drawn, 0.5, 0.02), value(plain, 0.5, 0.02) * 0.7, "darker at the top")
        XCTAssertEqual(value(drawn, 0.5, 0.9), value(plain, 0.5, 0.9), accuracy: 0.0005, "as it was below")
        XCTAssertEqual(masks.coverageText(of: try XCTUnwrap(s.maskItems.first)), "", "no share, but not missing")
        // Detail stops at skin, so a gradient with detail needs the skin measured.
        s[layer: id].texture = 0.5
        XCTAssertTrue(s.needsMasks)
        XCTAssertTrue(s.needsFaceParts)
        s[layer: id].texture = 0
        s.addSelection(.sky, mode: .add, toLayer: id)
        XCTAssertTrue(s.needsMasks, "the sky is measured")
    }

    /// Drawn inline, never held: a handle drag would make a new bitmap every frame. A mask with
    /// one isn't held either.
    func testNotHeld() throws {
        let held = HeldMaps(rect: guide.extent)
        var l = Mask(.linearGradient)
        func resolve() -> CIImage? {
            EditRenderer.$heldMaps.withValue(held) { EditRenderer.MaskResolver(masks: masks, guide: guide).mask(l) }
        }
        XCTAssertNotNil(resolve())
        l.addSelection(.radialGradient, mode: .subtract)
        XCTAssertNotNil(resolve())
        XCTAssertEqual(held.made, 0)
    }

    /// `allCases` is every region but the drawn ones (the measured ones).
    func testAllCasesAreTheMeasuredRegions() {
        let every: [MaskRegion] = [.sky, .mountains, .greenery, .flowers, .water, .buildings, .walls, .windows, .ground,
                                   .vehicles, .animals, .background, .subject, .person, .skin, .linearGradient, .radialGradient, .brush]
        for region in every { XCTAssertEqual(MaskRegion.allCases.contains(region), !region.isDrawn, "\(region)") }
        XCTAssertEqual(MaskRegion.allCases.count + MaskRegion.drawn.count, every.count)
    }

    /// `shownPoint` undoes `decodedPoint` through a crop, a straighten, a quarter turn and a
    /// mirror.
    func testShownPointUndoesDecodedPoint() {
        var s = EditSettings()
        s.crop = .init(x: 0.1, y: 0.2, width: 0.6, height: 0.5)
        s.straighten = 7
        s.rotation = 1
        s.mirrored = true
        let size = CGSize(width: 6000, height: 4000)
        for p in [CGPoint(x: 0.2, y: 0.3), CGPoint(x: 0.8, y: 0.6), CGPoint(x: 0.5, y: 0.5)] {
            for cropShown in [true, false] {
                let d = EditRenderer.decodedPoint(p, settings: s, size: size, cropShown: cropShown)
                let back = EditRenderer.shownPoint(d, settings: s, size: size, cropShown: cropShown)
                XCTAssertEqual(back.x, p.x, accuracy: 1e-9)
                XCTAssertEqual(back.y, p.y, accuracy: 1e-9)
            }
        }
    }
}
