import CoreImage
@testable import LightsmithKit
import simd
import XCTest

/// Film engine M4 and M5 (`docs/FILM-PLAN.md`): the Light controls on the film path, and the
/// Stock tool's choices and Before. Highlights,
/// Shadows and the masks' tone change the light before the stock; Contrast steepens the stock's
/// curve on its log codes; Whites and Blacks are paper levels after it. On the synthetic bands
/// DNG and single colours, so it runs on CI (the prototype's measurements on the sample RAFs:
/// `FilmLightProbeTests`).
final class FilmLightTests: XCTestCase {
    let bands = FilmRenderTests()

    var standard: EditSettings {
        var s = EditSettings()
        s.stock = StockLibrary.standardID
        s.baseExposure = StockLibrary.startExposure
        return s
    }

    func luma(_ c: SIMD3<Float>) -> Double { SRGB.luma(Double(c.x), Double(c.y), Double(c.z)) }

    /// The three bands' luminance (deep shadow, mid-tone, bright) rendered with `change`.
    func bandStops(_ change: (inout EditSettings) -> Void) throws -> [Double] {
        var s = standard
        change(&s)
        let src = try bands.fixture()
        return bands.thirds(try EditRenderer.render(src, settings: s)).map { log2(luma($0)) }
    }

    /// Shadows lifts the dark band most and leaves the bright one nearly alone; Highlights the
    /// other way round. Both work with and without the local part.
    func testShadowsAndHighlightsMoveTheirOwnTones() throws {
        let none = try bandStops { _ in }
        for local in [0.0, FilmTuning.shadowsLocal, 1.0] {
            let lifted = try bandStops { $0.shadows = 1; $0.shadowsLocal = local }
            let d = zip(lifted, none).map { $0 - $1 }
            XCTAssertGreaterThan(d[0], 0.4, "Shadows +1 at \(local) local lifts the shadows: \(d)")
            XCTAssertGreaterThan(d[0], d[1] + 0.2)
            XCTAssertLessThan(abs(d[2]), 0.1, "the bright band stays")
            let pulled = try bandStops { $0.highlights = -1; $0.highlightsLocal = local }
            let h = zip(pulled, none).map { $0 - $1 }
            XCTAssertLessThan(h[2], -0.25, "Highlights −1 at \(local) local pulls the bright band down: \(h)")
            XCTAssertLessThan(h[2], h[1] - 0.1)
            XCTAssertLessThan(abs(h[0]), abs(h[2]) / 3, "the shadows move far less: \(h) at \(local)")
        }
        XCTAssertTrue(EditAnalysis.isNeeded(for: { var s = standard; s.shadows = 0.5; return s }()), "the local part needs the base layer")
    }

    /// Contrast spreads the bands apart around mid-grey, lowering it brings them together;
    /// Whites brightens the bright band, Blacks +1 lifts the dark one, −1 crushes it.
    func testContrastWhitesAndBlacks() throws {
        let none = try bandStops { _ in }
        let up = try bandStops { $0.contrast = 1 }, down = try bandStops { $0.contrast = -1 }
        XCTAssertGreaterThan(up[2] - up[0], none[2] - none[0] + 0.5, "\(up) vs \(none)")
        XCTAssertLessThan(down[2] - down[0], none[2] - none[0] - 0.5)
        let whites = try bandStops { $0.whites = 1 }
        XCTAssertGreaterThan(whites[2] - none[2], 0.1)
        let lifted = try bandStops { $0.blacks = 1 }, crushed = try bandStops { $0.blacks = -1 }
        XCTAssertGreaterThan(lifted[0] - none[0], 0.3)
        XCTAssertLessThan(crushed[0] - none[0], -0.3)
        XCTAssertEqual(lifted[2], none[2], accuracy: 0.1)
    }

    /// The Core Image path's Contrast is the CPU reference's (codes stepped about mid-grey's).
    func testContrastMatchesReference() throws {
        let stock = try XCTUnwrap(StockLibrary.stock("portra400"))
        let light: [SIMD3<Float>] = (-8...5).map { SIMD3(repeating: Float(0.18 * pow(2, Double($0)))) } + [SIMD3(0.3, 0.1, 0.02)]
        for contrast in [-1.0, 0.5] {
            let got = StockTests.render(light) { stock.render($0, contrast: contrast) }
            for (g, x) in zip(got, light) {
                let want = stock.render(linear: x, contrast: contrast)
                XCTAssertLessThan(ColourMaths.deltaE2000(g, want), 1, "contrast \(contrast) at \(x): \(g) vs \(want)")
            }
        }
        // Mid-grey's code doesn't move.
        let grey = SIMD3<Float>(repeating: Float(stock.header.input.middleGrey))
        XCTAssertEqual(stock.render(linear: grey, contrast: 1), stock.render(linear: grey))
    }

    /// A region's tone: exposure scales the light; contrast leaves its mid-tone where it is and
    /// moves tones away from (or toward) it in stops.
    func testRegionTone() throws {
        let light: [SIMD3<Float>] = [SIMD3(repeating: 0.02), SIMD3(repeating: 0.08), SIMD3(repeating: 0.32)]
        func stops(_ body: (CIImage) -> CIImage) -> [Double] {
            StockTests.render(light, body).map { log2(SRGB.decode(Double($0.y))) }
        }
        let before = light.map { log2(Double($0.y)) }
        let brighter = stops { FilmLight.regionTone($0, exposure: 1, contrast: 0, pivot: 0.08) }
        for (a, b) in zip(brighter, before) { XCTAssertEqual(a - b, 1, accuracy: 0.02) }
        let k = FilmTuning.contrastStrength
        let steeper = stops { FilmLight.regionTone($0, exposure: 0, contrast: 1, pivot: 0.08) }
        XCTAssertEqual(steeper[1], before[1], accuracy: 0.02, "the pivot stays")
        XCTAssertEqual(steeper[0] - before[0], -2 * k, accuracy: 0.03)
        XCTAssertEqual(steeper[2] - before[2], 2 * k, accuracy: 0.03)
    }

    /// A region's mid-tone (measured on Apple's render) as film light: Standard's curve undone,
    /// so Standard renders it back where it was measured.
    func testRegionMidtoneUndoesStandard() throws {
        let standard = try XCTUnwrap(StockLibrary.standard)
        let s = self.standard
        for mid in [0.2, 0.45, 0.8] {
            let tones = RegionTones(lumas: [Float](repeating: Float(mid), count: 9), weights: [])
            let x = EditRenderer.filmMidtone(tones, settings: s)
            let back = standard.render(linear: SIMD3(repeating: Float(x)), exposure: s.baseExposure)
            XCTAssertEqual(Double(back.y), mid, accuracy: 0.01)
        }
    }

    /// The new settings save and load; edits from before them open at the defaults.
    func testSettingsRoundTrip() throws {
        var s = standard
        (s.shadowsLocal, s.highlightsLocal, s.contrast) = (0.7, 0.1, -0.3)
        XCTAssertEqual(EditSettings.decode(try s.encoded()), s)
        let old = try XCTUnwrap(EditSettings.decode(Data(#"{"version": 9, "classicVersion": 8, "stock": "standard"}"#.utf8)))
        XCTAssertEqual(old.shadowsLocal, FilmTuning.shadowsLocal)
        XCTAssertEqual(old.highlightsLocal, FilmTuning.highlightsLocal)
        XCTAssertEqual(old.contrast, 0)
    }

    /// Version 12 (`docs/AUTO-PLAN.md`, A3): a new edit's Local shares follow its sliders and
    /// aren't saved; an edit from 11 keeps its stored shares, or the defaults when it has none.
    func testLocalFollowsStrength() throws {
        var s = standard
        (s.shadows, s.highlights) = (0.10, -0.10)
        XCTAssertEqual(s.effectiveShadowsLocal, FilmTuning.shadowsLocal, accuracy: 1e-9)
        XCTAssertEqual(s.effectiveHighlightsLocal, FilmTuning.highlightsLocal, accuracy: 1e-9)
        (s.shadows, s.highlights) = (0.40, -0.40)
        XCTAssertEqual(s.effectiveShadowsLocal, 0.20 + 0.8 * 0.25, accuracy: 1e-9)
        XCTAssertEqual(s.effectiveHighlightsLocal, 0.40 + 0.5 * 0.25, accuracy: 1e-9)
        s.shadows = 1
        XCTAssertEqual(s.effectiveShadowsLocal, FilmTuning.localMax, accuracy: 1e-9)
        let json = String(decoding: try s.encoded(), as: UTF8.self)
        XCTAssertFalse(json.contains("Local"), "a following share isn't saved")
        XCTAssertEqual(EditSettings.decode(try s.encoded()), s)
        let eleven = try XCTUnwrap(EditSettings.decode(Data(#"{"version": 11, "stock": "standard", "shadows": 0.5}"#.utf8)))
        XCTAssertEqual(eleven.shadowsLocal, FilmTuning.shadowsLocal)
        XCTAssertEqual(eleven.effectiveShadowsLocal, FilmTuning.shadowsLocal)
        let stored = try XCTUnwrap(EditSettings.decode(Data(#"{"version": 11, "stock": "standard", "shadowsLocal": 0.6}"#.utf8)))
        XCTAssertEqual(stored.effectiveShadowsLocal, 0.6)
    }

    // MARK: M5 editor

    /// The stock picker's choices: a bundled stock clears any look; a custom stock is Standard
    /// with the imported table; Intensity is the stock's mix, or the table's amount.
    func testStockChoices() throws {
        var s = standard
        s.look = CustomLookRef(id: "abc", name: "Teal")
        let portra = StockChoice.stock("portra400").applied(to: s)
        XCTAssertEqual(portra.stock, "portra400")
        XCTAssertNil(portra.look, "a bundled stock leaves the custom one")
        XCTAssertEqual(StockChoice(portra), .stock("portra400"))
        let ref = CustomLookRef(id: "abc", name: "Teal")
        let custom = StockChoice.custom(ref).applied(to: portra)
        XCTAssertEqual(custom.stock, StockLibrary.standardID)
        XCTAssertEqual(custom.look, ref)
        XCTAssertEqual(StockChoice(custom), .custom(ref))
        XCTAssertEqual(StockChoice(EditSettings()), .stock(StockLibrary.standardID))
        XCTAssertNil(StockChoice.stock(StockLibrary.standardID).intensity)
        XCTAssertEqual(StockChoice.stock("portra400").intensity, \EditSettings.stockAmount)
        XCTAssertEqual(StockChoice.custom(ref).intensity, \EditSettings.lookAmount)
        // A custom stock whose table isn't on this device renders as Standard.
        let src = try bands.fixture()
        let a = bands.thirds(try EditRenderer.render(src, settings: custom))
        let b = bands.thirds(try EditRenderer.render(src, settings: standard))
        bands.assertClose(a, b, relative: 1e-4, "missing custom stock")
    }

    /// Before on a film edit: the default stock with no edits (as a new edit opens), keeping the
    /// crop and straighten.
    func testBeforeKeepsTheCrop() {
        var s = StockChoice.stock("portra400").applied(to: standard)
        (s.exposure, s.shadows, s.straighten) = (0.7, 0.5, 3)
        s.crop = EditSettings.Crop(x: 0.1, y: 0.2, width: 0.5, height: 0.5)
        let before = s.before
        XCTAssertEqual(before.stock, StockLibrary.defaultID)
        XCTAssertEqual(before.stockAmount, StockLibrary.defaultAmount)
        XCTAssertEqual(before.baseExposure, s.baseExposure)
        XCTAssertEqual(before.exposure, 0)
        XCTAssertEqual(before.shadows, 0)
        XCTAssertEqual(before.crop, s.crop)
        XCTAssertEqual(before.straighten, 3)
    }

    /// New edits open on Classic at 70 % (owner, Dec 2); Neutral stays what an edit saved
    /// without a stock means, and a stock picked later keeps the Intensity.
    func testNewEditsOpenOnClassicAtSeventyPercent() throws {
        XCTAssertEqual(StockLibrary.defaultID, "classic")
        var s = EditSettings().withNewEditDefaults
        XCTAssertEqual(s.stock, "classic")
        XCTAssertEqual(s.stockAmount, 0.7)
        XCTAssertEqual(EditSettings().stock, StockLibrary.standardID)
        s = StockChoice.stock("velvia100").applied(to: s)
        XCTAssertEqual(s.stockAmount, 0.7)
        let old = try XCTUnwrap(EditSettings.decode(Data(#"{"version":12}"#.utf8)))
        XCTAssertEqual(old.stock, StockLibrary.standardID)
    }
}
