import CoreImage
@testable import FujiDropKit
import ImageIO
import XCTest

/// Film engine M2 (`docs/FILM-PLAN.md`): a film edit (`EditSettings.stock` set) decodes linear and
/// renders through its stock; the editor's preview, its sharp zoomed-in area and the saved HEIC
/// agree. On a synthetic linear DNG, so it runs on CI. (The Standard-vs-classic gate needs the
/// sample RAFs: `FilmPathProbeTests`.)
final class FilmRenderTests: XCTestCase {
    /// Three bands (deep shadow, mid-tone, bright) of a warm colour.
    func fixture() throws -> EditRenderer.Source { try EditorStage23Tests.bandsDNG(tint: SIMD3(1.2, 1.0, 0.7)) }

    /// Mean linear RGB of each third (left to right), inset from the bands' edges.
    func thirds(_ image: CIImage) -> [SIMD3<Float>] {
        let e = image.extent.integral
        let w = Int(e.width), h = Int(e.height)
        let px = EditRenderer.rgbaFloats(image, bounds: e, colorSpace: EditRenderer.linearSRGB)
        return (0..<3).map { k in
            var s = SIMD3<Float>(repeating: 0), n: Float = 0
            for y in (h / 6)..<(h * 5 / 6) {
                for x in (w * k / 3 + w / 18)..<(w * (k + 1) / 3 - w / 18) {
                    let i = (y * w + x) * 4
                    s += SIMD3(px[i], px[i + 1], px[i + 2])
                    n += 1
                }
            }
            return s / n
        }
    }

    func assertClose(_ a: [SIMD3<Float>], _ b: [SIMD3<Float>], relative: Float, _ label: String,
                     file: StaticString = #filePath, line: UInt = #line) {
        for (k, (x, y)) in zip(a, b).enumerated() {
            for c in 0..<3 {
                XCTAssertEqual(x[c], y[c], accuracy: max(abs(y[c]) * relative, 2e-4), "\(label): third \(k), channel \(c)",
                               file: file, line: line)
            }
        }
    }

    var portra: EditSettings {
        var s = EditSettings()
        s.stock = "portra400"
        s.stockAmount = 0.6
        s.exposure = 0.5
        s.vibrance = 0.2
        return s
    }

    func testFilmEditDecodesLinear() throws {
        let src = try fixture()
        let film = portra, classic = EditSettings()
        let decoded = try EditRenderer.decode(src, settings: film)
        let linear = try EditRenderer.decodeLinear(src, settings: film)
        assertClose(thirds(decoded), thirds(linear), relative: 1e-4, "film decode is the linear one")
        // The bands' light, in linear proportion (0.01 : 0.1 : 0.6) once decoded linear.
        let y = thirds(decoded).map { SRGB.luma(Double($0.x), Double($0.y), Double($0.z)) }
        XCTAssertEqual(y[1] / y[0], 10, accuracy: 0.3)
        XCTAssertEqual(y[2] / y[1], 6, accuracy: 0.2)
        XCTAssertFalse(film.sameDecode(as: classic), "the pipelines decode differently")
        var standard = classic
        standard.stock = StockLibrary.standardID
        XCTAssertFalse(standard.sameDecode(as: classic))
        XCTAssertTrue(standard.sameDecode(as: { var s = standard; s.stock = "portra400"; return s }()),
                      "switching stock keeps the decode")
        XCTAssertFalse(EditAnalysis.isNeeded(for: film), "nothing in a film edit needs it yet but dehaze")
    }

    /// Intensity 0 is Standard; 1 is the stock alone; an unknown stock renders as Standard.
    func testIntensityAndUnknownStock() throws {
        let src = try fixture()
        var standard = EditSettings()
        standard.stock = StockLibrary.standardID
        var none = portra
        none.stockAmount = 0
        none.exposure = 0
        none.vibrance = 0
        let reference = thirds(try EditRenderer.render(src, settings: standard))
        // Intensity 0 shows Standard at its own constant: as a Standard edit with the base moved
        // by the difference.
        var asStandard = standard
        asStandard.baseExposure += StockLibrary.exposureConstant(nil) - StockLibrary.exposureConstant("portra400")
        assertClose(thirds(try EditRenderer.render(src, settings: none)), thirds(try EditRenderer.render(src, settings: asStandard)),
                    relative: 3e-3, "Intensity 0")
        var unknown = standard
        unknown.stock = "made-in-a-newer-app"
        assertClose(thirds(try EditRenderer.render(src, settings: unknown)), reference, relative: 1e-4, "unknown stock")
        var full = none
        full.stockAmount = 1
        let portra = thirds(try EditRenderer.render(src, settings: full))
        XCTAssertLessThan(portra[1].y, reference[1].y * 0.8, "Portra keeps mid-grey where Apple's curve lifts it")
    }

    /// M3: picking a stock moves the base exposure by the stocks' constants (classic counts as
    /// Standard), so the picture keeps its brightness; masks stay measured at the classic
    /// exposure; our DNGs have no DR push.
    func testStockSwitchKeepsBrightnessAndMasks() throws {
        let src = try fixture()
        XCTAssertEqual(src.dynamicRangeStops, 0, "a DNG has no DR push")
        XCTAssertEqual(src.filmBaseExposure(stock: "portra400"), StockLibrary.exposureConstant("portra400"))
        var s = EditSettings()
        s.baseExposure = 0.6
        let masksAt = s.maskExposure
        s.selectStock(StockLibrary.standardID)
        XCTAssertEqual(s.baseExposure, 0.6, accuracy: 1e-12, "classic counts as Standard")
        s.selectStock("portra400")
        XCTAssertEqual(s.baseExposure - 0.6, StockLibrary.exposureConstant("portra400") - StockLibrary.exposureConstant(nil), accuracy: 1e-12)
        XCTAssertEqual(s.maskExposure, masksAt, accuracy: 1e-12, "masks don't need measuring again")
        // Mid-tone brightness through Portra at its start is near Standard's at its start.
        var standard = EditSettings()
        standard.stock = StockLibrary.standardID
        standard.baseExposure = src.filmBaseExposure(stock: StockLibrary.standardID)
        var portra = standard
        portra.selectStock("portra400")
        let a = thirds(try EditRenderer.render(src, settings: standard))[1], b = thirds(try EditRenderer.render(src, settings: portra))[1]
        XCTAssertEqual(log2(b.y / a.y), 0, accuracy: 0.35, "Standard \(a.y), Portra \(b.y)")
        s.selectStock(nil)
        XCTAssertEqual(s.baseExposure, 0.6, accuracy: 1e-12, "back to classic, back to its exposure")
    }

    /// The editor's preview (decoded at `EditAnalysis.decodeLongEdge` scale, then finished), a
    /// detail render (another scale, cropped to the zoomed area), the full-size render and the
    /// saved HEIC agree.
    func testPreviewDetailAndSaveMatch() throws {
        let src = try fixture()
        let s = portra
        let full = try EditRenderer.render(src, settings: s)
        let reference = thirds(full)
        let preview = EditRenderer.finish(try EditRenderer.decode(src, settings: s, scale: 0.4), settings: s)
        assertClose(thirds(preview), reference, relative: 0.02, "preview")
        // Detail: the middle third at another scale, against the same area of the full render.
        let detail = try EditRenderer.render(src, settings: s, scale: 0.75)
        func middle(_ image: CIImage) -> SIMD3<Float> {
            let e = image.extent
            return thirds(image.cropped(to: CGRect(x: e.width / 3, y: 0, width: e.width / 3, height: e.height))
                .transformed(by: CGAffineTransform(translationX: -e.width / 3, y: 0)))[1]
        }
        assertClose([middle(detail)], [middle(full)], relative: 0.02, "detail")

        let out = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).heic")
        defer { try? FileManager.default.removeItem(at: out) }
        try EditRenderer.writeHEIC(src, settings: s, to: out)
        // The HEIC is display P3, 0…1: compare it with the render as a display shows it.
        func shown(_ image: CIImage) throws -> [SIMD3<Float>] {
            let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBA16,
                                                                      colorSpace: EditRenderer.displayP3))
            return thirds(CIImage(cgImage: cg))
        }
        assertClose(try shown(XCTUnwrap(CIImage(contentsOf: out))), try shown(full), relative: 0.02, "saved HEIC")
    }

    func testSettingsRoundTripAndClear() throws {
        var s = portra
        s.crop = .init(x: 0.1, y: 0, width: 0.8, height: 1)
        let back = try XCTUnwrap(EditSettings.decode(try s.encoded()))
        XCTAssertEqual(back, s)
        XCTAssertEqual(back.stock, "portra400")
        XCTAssertEqual(back.stockAmount, 0.6)
        XCTAssertNil(EditSettings.decode(Data(#"{"version":8}"#.utf8))?.stock, "older edits are classic")
        XCTAssertEqual(EditSettings.decode(Data(#"{"version":8,"stock":"standard"}"#.utf8))?.stockAmount, 1)
        XCTAssertEqual(s.cleared.stock, StockLibrary.standardID, "a film edit clears to Standard")
        XCTAssertEqual(s.cleared.stockAmount, 1)
        XCTAssertNil(EditSettings().cleared.stock, "a classic edit stays classic")
    }

    /// Film edits save as version 9, which apps before the film engine (version 8) refuse as
    /// "newer" instead of opening as classic and dropping the stock; classic edits stay 8.
    func testFilmEditsSaveAsVersion9() throws {
        func savedVersion(_ s: EditSettings) throws -> Int? {
            try (JSONSerialization.jsonObject(with: s.encoded()) as? [String: Any])?["version"] as? Int
        }
        XCTAssertEqual(try savedVersion(portra), EditSettings.filmVersion)
        XCTAssertEqual(try savedVersion(EditSettings()), EditSettings.currentVersion)
        var back = try XCTUnwrap(EditSettings.decode(try portra.encoded()))
        XCTAssertEqual(back.stock, "portra400")
        back.stock = nil
        XCTAssertEqual(try savedVersion(back), EditSettings.currentVersion, "back to Classic: version 8 again")
        XCTAssertNil(EditSettings.decode(Data(#"{"version":9}"#.utf8)), "a version-9 edit without a stock isn't ours yet")
    }

    /// Standard takes Core Image's black offset off the light, scaled by the decode's exposure,
    /// as the classic render does: rendering at exposure e is the table on light minus k · 2^e.
    func testStandardBlackOffsetFollowsExposure() throws {
        let standard = try XCTUnwrap(StockLibrary.standard)
        let k = try XCTUnwrap(standard.header.blackOffset)
        XCTAssertEqual(k, 0.00183, accuracy: 0.0002)
        XCTAssertNil(try XCTUnwrap(StockLibrary.stock("portra400")).header.blackOffset, "films have none")
        let light: [SIMD3<Float>] = [0.004, 0.01, 0.05, 0.18].map { SIMD3(repeating: $0) }
        for e in [0.0, 1.5] {
            let got = StockTests.render(light) { standard.render($0, exposure: e) }
            let want = StockTests.render(light.map { $0 - Float(k * pow(2, e)) }) { standard.render($0) }
            for (g, w) in zip(got, want) { XCTAssertEqual(g.y, w.y, accuracy: 2e-3, "exposure \(e)") }
            for (i, l) in light.enumerated() {
                XCTAssertEqual(got[i].y, standard.render(linear: l, exposure: e).y, accuracy: 2e-3, "CPU, exposure \(e)")
            }
        }
        // More exposure, more black taken off (relative to the light): deep shadows darker.
        let dark = StockTests.render([SIMD3(repeating: 0.004 * 4)]) { standard.render($0, exposure: 2) }[0].y
        let darkAt0 = StockTests.render([SIMD3(repeating: 0.004)]) { standard.render($0, exposure: 0) }[0].y
        XCTAssertGreaterThan(dark, darkAt0)
    }
}
