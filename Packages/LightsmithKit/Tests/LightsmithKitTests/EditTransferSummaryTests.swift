import CoreGraphics
import XCTest
@testable import LightsmithKit

/// The paste sheet's numbers (docs/PRESETS-PLAN.md, B4): values for Fixed, offsets for Auto.
final class EditTransferSummaryTests: XCTestCase {
    func testLightAsValuesAndOnAuto() {
        var auto = EditSettings()
        (auto.exposure, auto.highlights) = (0.2, -0.3)
        var s = auto
        (s.exposure, s.highlights, s.contrast) = (0.5, -0.5, 0.1)
        let copied = CopiedEdit(settings: s, auto: auto)
        XCTAssertEqual(copied.summary(.light, mode: .fixed), "Exposure +0.50 EV · Contrast +10 · Highlights -50")
        XCTAssertEqual(copied.summary(.light, mode: .auto), "Exposure +0.30 EV · Contrast +10 · Highlights -20 on Auto")
        XCTAssertEqual(CopiedEdit(settings: auto, auto: auto).summary(.light, mode: .auto), "as Auto")
        XCTAssertEqual(CopiedEdit(settings: EditSettings()).summary(.detail, mode: .fixed), "nothing to paste")
    }

    func testWhiteBalance() {
        var s = EditSettings()
        XCTAssertEqual(CopiedEdit(settings: s).summary(.whiteBalance, mode: .fixed), "as shot")
        (s.temperature, s.tint) = (5010, 14)
        let shot = EditSettings.Balance(kelvin: 5600, tint: 10)
        XCTAssertEqual(CopiedEdit(settings: s, asShot: shot).summary(.whiteBalance, mode: .fixed), "5000 K · Tint +4",
                       "as the sliders show them: Kelvin to 50, Tint from as shot")
        s.tint = 4
        var auto = s
        auto.temperature = 6250   // 160 mireds against the edit's 200: a lower Kelvin, so the edit is cooler
        auto.tint = 0
        XCTAssertEqual(CopiedEdit(settings: s, auto: auto).summary(.whiteBalance, mode: .auto), "40 mireds cooler · Tint +4 than Auto")
        // As shot on the source: its own as shot stands in.
        let asShot = CopiedEdit(settings: EditSettings(), auto: auto, asShot: .init(kelvin: 5000, tint: 0))
        XCTAssertEqual(asShot.summary(.whiteBalance, mode: .auto), "40 mireds cooler than Auto")
        // No as shot known: the stored tint, and the Tint difference even without Kelvins.
        XCTAssertEqual(CopiedEdit(settings: s).summary(.whiteBalance, mode: .fixed), "5000 K · Tint +4")
        var unknown = EditSettings(), unknownAuto = EditSettings()
        (unknown.tint, unknownAuto.temperature, unknownAuto.tint) = (6, 6000, 2)
        XCTAssertEqual(CopiedEdit(settings: unknown, auto: unknownAuto).summary(.whiteBalance, mode: .auto),
                       "warmer or cooler · Tint +4 than Auto")
    }

    func testRegionsAndFaces() {
        var auto = EditSettings()
        auto[.sky] = .init(exposure: -0.4)
        auto[.background] = .init(exposure: -0.2)
        var s = auto
        if let i = s.layerIndex(.background) { s.layers.remove(at: i) }
        s.layers.append(Mask(gradient: .standard(.linearGradient), adjustments: .init(exposure: -0.3)))
        s.faceSkin = 0.4
        s.faceBlemishes = 0.5
        let copied = CopiedEdit(settings: s, auto: auto)
        XCTAssertEqual(copied.summary(.regions, mode: .fixed), "Sky · removes Background · 1 gradient")
        XCTAssertEqual(copied.summary(.faces, mode: .fixed), "Smooth Skin +40 · Blemishes +50")
    }

    /// Density is a Color slider of its own, not "Color Editor"; Soften shows only off its start.
    func testColourDensityAndSoften() {
        var s = EditSettings()
        s.soften = EditSettings.defaultSoften
        XCTAssertEqual(CopiedEdit(settings: s).summary(.colour, mode: .fixed), "nothing to paste")
        s.colorStudio.density = 0.2
        s.soften = 0.8
        XCTAssertEqual(CopiedEdit(settings: s).summary(.colour, mode: .fixed), "Density +20 · Soften 80")
    }

    /// Each slider's value as its readout shows it, and in a line of text.
    func testControlReadouts() {
        XCTAssertEqual(EditControl.contrast.label(0.25), "25")
        XCTAssertEqual(EditControl.contrast.text(0.25), "+25")
        XCTAssertEqual(EditControl.contrast.text(-0.001), "+0", "never -0")
        XCTAssertEqual(EditControl.exposure.label(0.3), "+0.30 EV")
        XCTAssertEqual(EditControl.straighten.text(-1.26), "-1.3°")
        XCTAssertEqual(EditControl.grain.text(0.25), "25")
        XCTAssertEqual(EditControl.grain.text(0.25, signed: true), "+25")
        XCTAssertEqual(EditControl.stockIntensity.label(0.8), "80%")
        XCTAssertEqual(EditControl.grainSize.label(0.1), "Fine")
        XCTAssertEqual(EditControl.grain.title, "Amount")
        XCTAssertEqual(EditControl.soften.defaultValue(EditSettings()), EditSettings.defaultSoften)
    }

    func testLookAndGeometry() {
        var s = EditSettings()
        s.grain = 0.25
        s.crop = .init(x: 0, y: 0.078125, width: 1, height: 0.84375)   // 6000 × 3375 of a 6000 × 4000 photo: 16:9
        s.straighten = -1.3
        let copied = CopiedEdit(settings: s, size: CGSize(width: 6000, height: 4000))
        XCTAssertEqual(copied.summary(.look, mode: .fixed), "Neutral · Grain 25")
        XCTAssertEqual(copied.summary(.geometry, mode: .fixed), "16:9 crop · Straighten -1.3°")
        XCTAssertEqual(copied.summary(.geometry, mode: .auto), "each photo's own Auto upright")
        s.rotation = 1
        XCTAssertEqual(CopiedEdit(settings: s, size: CGSize(width: 6000, height: 4000)).summary(.geometry, mode: .fixed),
                       "9:16 crop · Straighten -1.3° · turned 90°", "as it shows, turned")
    }
}
