import CoreGraphics
import XCTest
@testable import LightsmithKit

/// Copy and paste (docs/PRESETS-PLAN.md, B1): each group in each mode on made-up settings.
final class EditTransferTests: XCTestCase {
    private let shot = EditSettings.Balance(kelvin: 5000, tint: 0)

    /// Every group off but `groups`.
    private func only(_ groups: [EditSettings.Group: GroupMode], gradients: Bool = false) -> PasteChoices {
        var c = PasteChoices(gradients: gradients)
        for g in EditSettings.Group.allCases { c[g] = groups[g] ?? .off }
        return c
    }

    private func paste(_ copied: CopiedEdit, onto target: PasteTarget, _ groups: [EditSettings.Group: GroupMode],
                       gradients: Bool = false) throws -> EditSettings {
        try copied.applied(onto: target, choices: only(groups, gradients: gradients))
    }

    // MARK: Choices

    func testDefaultsAndRememberedChoicesRoundTrip() throws {
        let d = PasteChoices.defaults
        XCTAssertEqual(d[.look], .fixed)
        XCTAssertEqual(d[.light], .auto)
        XCTAssertEqual(d[.detail], .fixed)
        XCTAssertEqual(d[.geometry], .off)
        XCTAssertFalse(d.gradients)
        var c = d
        c[.look] = .auto
        XCTAssertEqual(c[.look], .fixed, "the look has no Auto: as is")
        c[.light] = .fixed
        c.gradients = true
        XCTAssertEqual(try JSONDecoder().decode(PasteChoices.self, from: JSONEncoder().encode(c)), c)
        let later = Data(#"{"modes":{"light":"fixed","sparkle":"auto"},"gradients":false,"newVariant":true}"#.utf8)
        let decoded = try JSONDecoder().decode(PasteChoices.self, from: later)
        XCTAssertEqual(decoded[.light], .fixed, "a group a later app added doesn't stop the rest decoding")
        XCTAssertEqual(decoded[.colour], .auto, "a group missing is at its default")
        XCTAssertTrue(decoded.newVariant)
    }

    func testNoSourceBaselinePastesAutoGroupsFixed() throws {
        var s = EditSettings()
        s.exposure = 0.7
        let copied = CopiedEdit(settings: s)
        XCTAssertEqual(copied.mode(.light, in: .defaults), .fixed)
        XCTAssertFalse(copied.needsTargetAuto(.defaults))
        let out = try paste(copied, onto: PasteTarget(settings: EditSettings()), [.light: .auto])
        XCTAssertEqual(out.exposure, 0.7)
    }

    func testTheAllRowSetsEveryGroupAndReadsBack() {
        let based = CopiedEdit(settings: EditSettings(), auto: EditSettings())
        let auto = based.settingAll(.auto, in: .defaults)
        XCTAssertEqual(auto[.look], .fixed, "Look has no Auto: As Is")
        XCTAssertEqual(auto[.light], .auto)
        XCTAssertEqual(based.allMode(in: auto), .auto)
        XCTAssertEqual(based.allMode(in: based.settingAll(.off, in: auto)), .off)
        var mixed = based.settingAll(.fixed, in: auto)
        XCTAssertEqual(based.allMode(in: mixed), .fixed)
        mixed[.light] = .off
        XCTAssertNil(based.allMode(in: mixed), "the groups differ: nothing picked")

        // No baseline: only Geometry offers Auto; the rest show Fixed.
        let bare = CopiedEdit(settings: EditSettings())
        let all = bare.settingAll(.auto, in: .defaults)
        XCTAssertEqual(all[.geometry], .auto)
        XCTAssertEqual(all[.light], .fixed)
        XCTAssertEqual(bare.allMode(in: all), .auto)
    }

    func testAutoGroupNeedsTheTargetsBaseline() {
        let copied = CopiedEdit(settings: EditSettings(), auto: EditSettings())
        XCTAssertTrue(copied.needsTargetAuto(.defaults))
        XCTAssertThrowsError(try paste(copied, onto: PasteTarget(settings: EditSettings()), [.light: .auto])) {
            XCTAssertEqual($0 as? PasteError, .needsTargetAuto)
        }
    }

    // MARK: Light, colour, detail, faces

    func testLightFixedAndAuto() throws {
        var auto = EditSettings()
        (auto.exposure, auto.highlights, auto.shadows) = (0.4, -0.3, 0.2)
        var s = auto
        (s.exposure, s.highlights, s.shadows, s.contrast, s.whites) = (0.9, -0.5, 0.2, 0.25, 0.1)
        let copied = CopiedEdit(settings: s, auto: auto)
        var tAuto = EditSettings()
        (tAuto.exposure, tAuto.highlights, tAuto.shadows, tAuto.contrast) = (-0.2, -0.8, 0.5, -0.4)
        var t = tAuto
        t.exposure = 1.5
        t.baseExposure = 0.66
        let target = PasteTarget(settings: t, auto: tAuto)

        let fixed = try paste(copied, onto: target, [.light: .fixed])
        XCTAssertEqual(fixed.exposure, 0.9)
        XCTAssertEqual(fixed.highlights, -0.5)
        XCTAssertEqual(fixed.contrast, 0.25)
        XCTAssertEqual(fixed.baseExposure, 0.66, "base exposure is the photo's")

        let shifted = try paste(copied, onto: target, [.light: .auto])
        XCTAssertEqual(shifted.exposure, -0.2 + 0.5, accuracy: 1e-9, "target's Auto plus the source's offset")
        XCTAssertEqual(shifted.highlights, -0.8 - 0.2, accuracy: 1e-9, "clamped to the slider")
        XCTAssertEqual(shifted.shadows, 0.5, accuracy: 1e-9, "no offset: the target's Auto")
        XCTAssertEqual(shifted.contrast, 0.25, "Auto never sets Contrast: as a value")
        XCTAssertEqual(shifted.whites, 0.1)
    }

    func testOffsetsClampToTheSliders() throws {
        var auto = EditSettings()
        auto.exposure = -1
        var s = auto
        s.exposure = 1.5
        var tAuto = EditSettings()
        tAuto.exposure = 1
        let out = try paste(CopiedEdit(settings: s, auto: auto), onto: PasteTarget(settings: tAuto, auto: tAuto), [.light: .auto])
        XCTAssertEqual(out.exposure, SliderRange.exposure.upperBound)
    }

    func testColourDetailAndFaces() throws {
        var auto = EditSettings()
        (auto.vibrance, auto.sharpening, auto.faceSkin) = (0.2, 0.3, 0.5)
        var s = auto
        (s.vibrance, s.saturation, s.sharpening, s.clarity, s.faceSkin, s.lensBlur) = (0.1, 0.15, 0.3, 0.2, 0.8, 0.4)
        s.noise = .init(luminance: 0.6, color: 0.5, sharpness: 0.4)
        var studio = ColorStudio()
        var red = ColorRange.Preset.red.range
        red.hueShift = 0.3
        studio.ranges = [red]
        s.colorStudio = studio
        var tAuto = EditSettings()
        (tAuto.vibrance, tAuto.sharpening, tAuto.faceSkin) = (0.4, 0, 0.9)
        let target = PasteTarget(settings: tAuto, auto: tAuto)
        let out = try paste(CopiedEdit(settings: s, auto: auto), onto: target, [.colour: .auto, .detail: .auto, .faces: .auto])
        XCTAssertEqual(out.vibrance, 0.3, accuracy: 1e-9)
        XCTAssertEqual(out.saturation, 0.15, accuracy: 1e-9)
        XCTAssertEqual(out.colorStudio, studio, "the colour editor as values")
        XCTAssertEqual(out.sharpening, 0, accuracy: 1e-9)
        XCTAssertEqual(out.clarity, 0.2, accuracy: 1e-9)
        XCTAssertEqual(out.lensBlur, 0.4, "Lens Blur as a value")
        XCTAssertEqual(out.noise, tAuto.noise, "noise reduction stays the target's, set for its ISO")
        XCTAssertNotEqual(out.noise, s.noise)
        XCTAssertEqual(out.faceSkin, 1, accuracy: 1e-9, "Face Enhance clamped at full")
    }

    func testLookIsCopiedAsIsAndNothingElse() throws {
        var s = EditSettings()
        (s.stock, s.stockAmount, s.grain, s.vignette, s.exposure) = ("portra", 0.7, 0.3, -0.2, 1)
        var t = EditSettings()
        t.exposure = -0.5
        let out = try paste(CopiedEdit(settings: s), onto: PasteTarget(settings: t), [.look: .fixed])
        XCTAssertEqual(out.stock, "portra")
        XCTAssertEqual(out.stockAmount, 0.7)
        XCTAssertEqual(out.grain, 0.3)
        XCTAssertEqual(out.vignette, -0.2)
        XCTAssertEqual(out.exposure, -0.5, "Light off")
    }

    // MARK: White balance

    func testWhiteBalanceFixedCopiesAsShotAsAsShot() throws {
        var t = EditSettings()
        (t.temperature, t.tint) = (6500, 10)
        let out = try paste(CopiedEdit(settings: EditSettings()), onto: PasteTarget(settings: t), [.whiteBalance: .fixed])
        XCTAssertNil(out.temperature, "as shot pastes as as shot")
        XCTAssertNil(out.tint)
        var s = EditSettings()
        (s.temperature, s.tint) = (4200, -6)
        let fixed = try paste(CopiedEdit(settings: s), onto: PasteTarget(settings: t), [.whiteBalance: .fixed])
        XCTAssertEqual(fixed.temperature, 4200)
        XCTAssertEqual(fixed.tint, -6)
    }

    func testWhiteBalanceAutoInMireds() throws {
        var auto = EditSettings()
        (auto.temperature, auto.tint) = (5000, 4)
        var s = auto
        (s.temperature, s.tint) = (4000, 9)   // 50 mireds warmer setting, tint +5
        var tAuto = EditSettings()
        (tAuto.temperature, tAuto.tint) = (6250, -2)   // 160 mireds
        let target = PasteTarget(settings: tAuto, auto: tAuto, asShot: EditSettings.Balance(kelvin: 6000, tint: 0))
        let out = try paste(CopiedEdit(settings: s, auto: auto), onto: target, [.whiteBalance: .auto])
        XCTAssertEqual(try XCTUnwrap(out.temperature), 1e6 / 210, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(out.tint), 3, accuracy: 1e-9)
    }

    func testWhiteBalanceAutoWithAsShotOnEitherSide() throws {
        // The source's Auto left it as shot (5000 K); the edit moved it.
        var s = EditSettings()
        s.temperature = 4000
        let copied = CopiedEdit(settings: s, auto: EditSettings(), asShot: shot)
        // The target's Auto left it as shot too: 6000 K, 166.7 mireds.
        let target = PasteTarget(settings: EditSettings(), auto: EditSettings(), asShot: EditSettings.Balance(kelvin: 6000, tint: 3))
        let out = try paste(copied, onto: target, [.whiteBalance: .auto])
        XCTAssertEqual(try XCTUnwrap(out.temperature), 1e6 / (1e6 / 6000 + 50), accuracy: 1e-6)
        XCTAssertNil(out.tint, "tint unchanged: the target's Auto's, as shot")

        XCTAssertThrowsError(try paste(CopiedEdit(settings: s, auto: EditSettings()), onto: target, [.whiteBalance: .auto]),
                             "the source's as shot is needed") { XCTAssertEqual($0 as? PasteError, .needsAsShot) }
        XCTAssertThrowsError(try paste(copied, onto: PasteTarget(settings: EditSettings(), auto: EditSettings()), [.whiteBalance: .auto]),
                             "and the target's") { XCTAssertEqual($0 as? PasteError, .needsAsShot) }
        let untouched = try paste(CopiedEdit(settings: EditSettings(), auto: EditSettings()),
                                  onto: PasteTarget(settings: EditSettings(), auto: EditSettings()), [.whiteBalance: .auto])
        XCTAssertNil(untouched.temperature, "no offset needs no as shot")
    }

    func testWhiteBalanceAutoClampsToTheTargetsSlider() throws {
        var s = EditSettings()
        s.temperature = 2500   // 200 mireds from a 5000 K as shot
        let copied = CopiedEdit(settings: s, auto: EditSettings(), asShot: shot)
        let target = PasteTarget(settings: EditSettings(), auto: EditSettings(), asShot: shot)
        let out = try paste(copied, onto: target, [.whiteBalance: .auto])
        XCTAssertEqual(try XCTUnwrap(out.temperature), 1e6 / (200 + EditRenderer.Source.temperatureSliderMireds), accuracy: 1e-6)
    }

    // MARK: Regions

    func testRegionsMergeByRegion() throws {
        var auto = EditSettings()
        auto[.sky] = .init(exposure: -0.4, saturation: 0.1)
        auto[.background] = .init(exposure: -0.3)
        var s = auto
        s[.sky].exposure = -0.6
        s[.subject] = .init(exposure: 0.2)
        if let i = s.layerIndex(.background) { s.layers.remove(at: i) }   // deleted by hand

        var tAuto = EditSettings()
        tAuto[.sky] = .init(exposure: -1.0, saturation: 0.3)
        tAuto[.background] = .init(exposure: -0.2)
        var t = tAuto
        t[.greenery] = .init(saturation: 0.4)
        t[.sky].contrast = 0.5
        let copied = CopiedEdit(settings: s, auto: auto)
        let target = PasteTarget(settings: t, auto: tAuto)

        let out = try paste(copied, onto: target, [.regions: .auto])
        XCTAssertEqual(out[.sky].exposure, -1.2, accuracy: 1e-9, "target's Auto plus the offset")
        XCTAssertEqual(out[.sky].saturation, 0.3, accuracy: 1e-9)
        XCTAssertEqual(out[.sky].contrast, 0, accuracy: 1e-9, "the pasted region replaces the target's")
        XCTAssertEqual(out[.subject].exposure, 0.2, accuracy: 1e-9, "a layer Auto didn't make: an offset from no change")
        XCTAssertNil(out.layerIndex(.background), "deleted from the source's Auto: removed")
        XCTAssertEqual(out[.greenery].saturation, 0.4, "the target's other layers stay")

        let fixed = try paste(copied, onto: target, [.regions: .fixed])
        XCTAssertEqual(fixed[.sky].exposure, -0.6)
        XCTAssertEqual(fixed[.sky].saturation, 0.1)
        XCTAssertNil(fixed.layerIndex(.background))
    }

    func testRegionMissingFromTheTargetIsSkipped() throws {
        var s = EditSettings()
        s[.sky] = .init(exposure: -0.5)
        s[.water] = .init(saturation: 0.2)
        let target = PasteTarget(settings: EditSettings(), regions: [.water])
        let out = try paste(CopiedEdit(settings: s), onto: target, [.regions: .fixed])
        XCTAssertNil(out.layerIndex(.sky), "no sky in the target")
        XCTAssertEqual(out[.water].saturation, 0.2)
    }

    func testRegionEdgeChokeIsAnOffset() throws {
        var auto = EditSettings()
        auto[.background] = .init(exposure: -0.3)
        auto.layers[0].steps.choke = 0.2
        var s = auto
        s.layers[0].steps = MaskSteps(choke: 0.3, feather: 0.4)
        var tAuto = EditSettings()
        tAuto[.background] = .init(exposure: -0.1)
        tAuto.layers[0].steps.choke = 0.5
        let out = try paste(CopiedEdit(settings: s, auto: auto), onto: PasteTarget(settings: tAuto, auto: tAuto), [.regions: .auto])
        let layer = out.layers[try XCTUnwrap(out.layerIndex(.background))]
        XCTAssertEqual(layer.steps.choke, 0.6, accuracy: 1e-9)
        XCTAssertEqual(layer.steps.feather, 0.4, "Auto never sets Feather: as a value")
    }

    func testPeopleAndSkinGoWithFaces() throws {
        var s = EditSettings()
        s[.person] = .init(exposure: 0.2)
        s[.skin] = .init(tint: 0.1)
        s[.sky] = .init(exposure: -0.5)
        let regions = try paste(CopiedEdit(settings: s), onto: PasteTarget(settings: EditSettings()), [.regions: .fixed])
        XCTAssertNil(regions.layerIndex(.person))
        XCTAssertNotNil(regions.layerIndex(.sky))
        let faces = try paste(CopiedEdit(settings: s), onto: PasteTarget(settings: EditSettings()), [.faces: .fixed])
        XCTAssertEqual(faces[.person].exposure, 0.2)
        XCTAssertEqual(faces[.skin].tint, 0.1)
        XCTAssertNil(faces.layerIndex(.sky))
    }

    func testDrawnMasksStayBehindAndGradientsAreOptional() throws {
        var s = EditSettings()
        s.layers.append(Mask(gradient: .standard(.linearGradient), adjustments: .init(exposure: -0.4)))
        s.layers.append(Mask(MaskSelection(source: .brush(MaskBrush())), adjustments: .init(exposure: 0.5)))
        s.layers.append(Mask(MaskSelection(source: .selected(MaskSelected())), adjustments: .init(exposure: 0.5)))
        var custom = Mask(id: UUID(), mask: AutoMaskRef(.sky, version: 3), adjustments: .init(contrast: 0.2))
        custom.addSelection(.linearGradient, mode: .intersect)
        s.layers.append(custom)
        let copied = CopiedEdit(settings: s)

        let without = try paste(copied, onto: PasteTarget(settings: EditSettings()), [.regions: .fixed])
        XCTAssertTrue(without.layers.isEmpty, "gradients off by default; brushes and smart selections never")

        let with = try paste(copied, onto: PasteTarget(settings: EditSettings()), [.regions: .fixed], gradients: true)
        XCTAssertEqual(with.layers.map(\.id), [s.layers[0].id, custom.id])
        XCTAssertNil(with.layers[1].selections[0].autoMask?.version, "on the target's own masks")
        let again = try paste(copied, onto: PasteTarget(settings: with), [.regions: .fixed], gradients: true)
        XCTAssertEqual(again.layers.count, 2, "pasting again replaces them")
    }

    /// A People mask pastes with Regions, as a region on the person's mask: where the target has
    /// people, not where it hasn't; never with Faces (Portrait's).
    func testAPeopleMaskPastesWithRegions() throws {
        var s = EditSettings()
        let id = s.addMaskItem(.people)
        s[layer: id].exposure = 0.5
        let copied = CopiedEdit(settings: s)
        let withPeople = try paste(copied, onto: PasteTarget(settings: EditSettings(), regions: [.person, .skin]), [.regions: .fixed])
        XCTAssertEqual(withPeople.layers.map(\.region), [.people])
        XCTAssertEqual(withPeople[layer: id].exposure, 0.5)
        let none = try paste(copied, onto: PasteTarget(settings: EditSettings(), regions: [.sky]), [.regions: .fixed])
        XCTAssertTrue(none.layers.isEmpty, "no people there")
        let faces = try paste(copied, onto: PasteTarget(settings: EditSettings(), regions: [.person, .skin]), [.faces: .fixed])
        XCTAssertTrue(faces.layers.isEmpty)
    }

    // MARK: Geometry

    func testGeometryFixedTakesTheCropAsAnAspectRatio() throws {
        var s = EditSettings()
        s.crop = .init(x: 0.1, y: 0.1, width: 0.5, height: 0.5)   // 3:2 on a 3:2 photo
        (s.straighten, s.vertical, s.rotation) = (2, 4, 1)
        let copied = CopiedEdit(settings: s, size: CGSize(width: 6000, height: 4000))
        let iphone = try paste(copied, onto: PasteTarget(settings: EditSettings(), size: CGSize(width: 4032, height: 3024)),
                               [.geometry: .fixed])
        XCTAssertEqual(iphone.crop.width, 1, accuracy: 1e-9)
        XCTAssertEqual(iphone.crop.height, (4.0 / 3) / 1.5, accuracy: 1e-9, "3:2 of a 4:3 photo, centred")
        XCTAssertEqual(iphone.crop.y, (1 - iphone.crop.height) / 2, accuracy: 1e-9)
        XCTAssertEqual(iphone.straighten, 2)
        XCTAssertEqual(iphone.vertical, 4)
        XCTAssertEqual(iphone.rotation, 1)

        let upright = try paste(copied, onto: PasteTarget(settings: EditSettings(), size: CGSize(width: 4000, height: 6000)),
                                [.geometry: .fixed])
        XCTAssertEqual(upright.crop.width, 1, accuracy: 1e-9, "a portrait photo gets the crop turned: 2:3")
        XCTAssertEqual(upright.crop.height, 1, accuracy: 1e-9)

        var square = s
        square.crop = .init(x: 0, y: 0, width: 2.0 / 3, height: 1)
        let sq = try paste(CopiedEdit(settings: square, size: CGSize(width: 6000, height: 4000)),
                           onto: PasteTarget(settings: EditSettings(), size: CGSize(width: 4000, height: 6000)), [.geometry: .fixed])
        XCTAssertEqual(sq.crop.width, 1, accuracy: 1e-9, "square stays square")
        XCTAssertEqual(sq.crop.height, 2.0 / 3, accuracy: 1e-9)

        var full = s
        full.crop = .full
        var cropped = EditSettings()
        cropped.crop = .init(x: 0.2, y: 0.2, width: 0.5, height: 0.5)
        let uncropped = try paste(CopiedEdit(settings: full), onto: PasteTarget(settings: cropped), [.geometry: .fixed])
        XCTAssertTrue(uncropped.crop.isFull, "full stays full")
    }

    func testGeometryAutoIsTheTargetsOwnUpright() throws {
        var s = EditSettings()
        (s.straighten, s.vertical) = (3, 5)
        var tAuto = EditSettings()
        (tAuto.straighten, tAuto.vertical) = (-1, 2)
        var t = EditSettings()
        t.crop = .init(x: 0.1, y: 0, width: 0.8, height: 1)
        let out = try paste(CopiedEdit(settings: s, auto: s), onto: PasteTarget(settings: t, auto: tAuto), [.geometry: .auto])
        XCTAssertEqual(out.straighten, -1)
        XCTAssertEqual(out.vertical, 2)
        XCTAssertEqual(out.crop, t.crop, "its own crop")
    }

    func testRemovalsAndPhotoValuesStay() throws {
        var s = EditSettings()
        (s.focal35, s.baseExposure) = (23, 0.5)
        var t = EditSettings()
        (t.focal35, t.baseExposure) = (26, 0.7)
        let all = Dictionary(uniqueKeysWithValues: EditSettings.Group.allCases.map { ($0, GroupMode.fixed) })
        let out = try paste(CopiedEdit(settings: s), onto: PasteTarget(settings: t), all, gradients: true)
        XCTAssertEqual(out.focal35, 26)
        XCTAssertEqual(out.baseExposure, 0.7)
        XCTAssertEqual(out.removals, t.removals)
    }

    // MARK: Review fixes

    func testGeometryAutoDoesNotNeedTheSourcesBaseline() throws {
        var s = EditSettings()
        (s.rotation, s.mirrored, s.straighten) = (1, true, 4)
        s.crop = .init(x: 0.1, y: 0.1, width: 0.5, height: 0.5)
        let copied = CopiedEdit(settings: s)
        XCTAssertEqual(copied.mode(.geometry, in: only([.geometry: .auto])), .auto)
        XCTAssertTrue(copied.needsTargetAuto(only([.geometry: .auto])))
        var tAuto = EditSettings()
        tAuto.straighten = -2
        let out = try paste(copied, onto: PasteTarget(settings: EditSettings(), auto: tAuto), [.geometry: .auto])
        XCTAssertEqual(out.straighten, -2, "the target's own upright")
        XCTAssertEqual(out.rotation, 0, "not the source's turns")
        XCTAssertFalse(out.mirrored)
        XCTAssertTrue(out.crop.isFull)
    }

    func testAnInvertedOrCombinedAutoLayerIsNotADeletion() throws {
        var auto = EditSettings()
        auto[.sky] = .init(exposure: -0.4)
        auto[.person] = .init(exposure: 0.2)
        auto[.skin] = .init(tint: 0.1)
        var s = auto
        s.toggleInverted(id: s.layers[try XCTUnwrap(s.layerIndex(.sky))].id)
        s.addSelection(.linearGradient, mode: .intersect, toLayer: s.layers[try XCTUnwrap(s.layerIndex(.skin))].id)
        var t = EditSettings()
        t[.sky] = .init(exposure: -1)
        t[.person] = .init(exposure: 0.5)
        let copied = CopiedEdit(settings: s, auto: auto)
        let regions = try paste(copied, onto: PasteTarget(settings: t, auto: EditSettings()), [.regions: .fixed])
        XCTAssertEqual(regions[.sky].exposure, -1, "inverted, not deleted: the target's stays")
        let faces = try paste(copied, onto: PasteTarget(settings: t, auto: EditSettings()), [.faces: .fixed])
        XCTAssertEqual(faces[.person].exposure, 0.2, "People pasted, and not removed with an unpasted Skin")
    }

    func testDeletingOnePeopleLayerKeepsTheOther() throws {
        var auto = EditSettings()
        auto[.person] = .init(exposure: 0.2)
        auto[.skin] = .init(tint: 0.1)
        var s = auto
        if let i = s.layerIndex(.skin) { s.layers.remove(at: i) }
        let out = try paste(CopiedEdit(settings: s, auto: auto), onto: PasteTarget(settings: auto, auto: auto), [.faces: .fixed])
        XCTAssertEqual(out[.person].exposure, 0.2)
        XCTAssertNil(out.layerIndex(.skin))
    }

    func testFacesSkipATargetWithoutPeople() throws {
        var s = EditSettings()
        s.faceSkin = 0.3
        s[.person] = .init(exposure: 0.2)
        let out = try paste(CopiedEdit(settings: s), onto: PasteTarget(settings: EditSettings(), regions: [.sky], hasFaces: false),
                            [.faces: .fixed])
        XCTAssertEqual(out.faceSkin, 0)
        XCTAssertFalse(out.usesFaces)
        XCTAssertNil(out.layerIndex(.person))

        // Faces found but no person mask: Face Enhance works on faces, so it's pasted.
        let faces = try paste(CopiedEdit(settings: s), onto: PasteTarget(settings: EditSettings(), regions: [.sky], hasFaces: true),
                              [.faces: .fixed])
        XCTAssertEqual(faces.faceSkin, 0.3)
        XCTAssertNil(faces.layerIndex(.person), "no People layer without the person mask")
    }

    func testAutoRegionKeepsWhatItsSlidersDontShow() throws {
        var auto = EditSettings()
        auto[.sky] = .init(exposure: -0.4)
        var s = auto
        s[.sky].highlights = 0.3   // not a Sky slider: kept as a value, as Fixed does
        let out = try paste(CopiedEdit(settings: s, auto: auto), onto: PasteTarget(settings: auto, auto: auto), [.regions: .auto])
        XCTAssertEqual(out[.sky].highlights, 0.3)
        XCTAssertEqual(out[.sky].exposure, -0.4, accuracy: 1e-9)
    }

    func testACustomLayerOnARegionsIDLeavesTheTargetsPlainLayer() throws {
        var auto = EditSettings()
        auto[.sky] = .init(exposure: -0.4)
        var s = auto
        let id = s.layers[try XCTUnwrap(s.layerIndex(.sky))].id
        s.addSelection(.linearGradient, mode: .intersect, toLayer: id)   // Sky less a gradient: still the region's id
        var t = EditSettings()
        t[.sky] = .init(exposure: -1)
        XCTAssertEqual(t.layers[try XCTUnwrap(t.layerIndex(.sky))].id, id, "the target's plain Sky has the same id")
        let copied = CopiedEdit(settings: s, auto: auto)
        let once = try paste(copied, onto: PasteTarget(settings: t, auto: auto), [.regions: .fixed], gradients: true)
        XCTAssertEqual(once[.sky].exposure, -1, "the target's plain Sky stays")
        XCTAssertEqual(once.layers.count, 2)
        let twice = try paste(copied, onto: PasteTarget(settings: once, auto: auto), [.regions: .fixed], gradients: true)
        XCTAssertEqual(twice.layers.map(\.id), once.layers.map(\.id), "pasting again replaces the copy")
    }

    func testCustomLayersNeedTheirRegionsAndSkipPeople() throws {
        var s = EditSettings()
        var sky = Mask(id: UUID(), mask: AutoMaskRef(.sky), adjustments: .init(contrast: 0.2))
        sky.addSelection(.linearGradient, mode: .intersect)
        var people = Mask(gradient: .standard(.linearGradient), adjustments: .init(exposure: 0.3))
        people.addSelection(.person, mode: .intersect)
        s.layers = [sky, people]
        let indoor = try paste(CopiedEdit(settings: s), onto: PasteTarget(settings: EditSettings(), regions: [.person, .skin]),
                               [.regions: .fixed], gradients: true)
        XCTAssertTrue(indoor.layers.isEmpty, "no sky in the target; People is Faces' own")
        let outdoor = try paste(CopiedEdit(settings: s), onto: PasteTarget(settings: EditSettings(), regions: [.sky]),
                                [.regions: .fixed], gradients: true)
        XCTAssertEqual(outdoor.layers.map(\.id), [sky.id])
    }

    func testCustomLayersLandInTheEditorsOrder() throws {
        var s = EditSettings()
        let gradient = Mask(gradient: .standard(.linearGradient), adjustments: .init(exposure: -0.4))
        s.layers = [gradient]
        var t = EditSettings()
        t[.subject] = .init(exposure: 0.2)
        let out = try paste(CopiedEdit(settings: s), onto: PasteTarget(settings: t), [.regions: .fixed], gradients: true)
        XCTAssertEqual(out.layers.first?.id, gradient.id, "drawn layers first")
    }

    func testOlderAndNewerChoicesDecode() throws {
        let newer = Data(#"{"modes":{"light":"sparkle","colour":"fixed"}}"#.utf8)
        let c = try JSONDecoder().decode(PasteChoices.self, from: newer)
        XCTAssertEqual(c[.light], .auto, "a mode this app doesn't know: the group's default")
        XCTAssertEqual(c[.colour], .fixed)
        XCTAssertFalse(c.gradients)
        XCTAssertFalse(c.newVariant)
    }
}
