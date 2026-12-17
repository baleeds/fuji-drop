import CoreImage
import simd
import XCTest
@testable import LightsmithKit

/// A refined stock's film tone (docs/STOCK-REFINERY-PLAN.md, milestone 6).
final class FilmToneTests: XCTestCase {
    func testTheEndsMoveAndTheCurveNeverTurnsBack() {
        XCTAssertEqual(FilmTone().luma(0.37), 0.37, accuracy: 1e-12)
        XCTAssertEqual(FilmTone(fade: 1).luma(0), FilmTone.fadeReach, accuracy: 1e-12)
        XCTAssertEqual(FilmTone(whitePoint: 1).luma(1), 1 - FilmTone.whiteReach, accuracy: 1e-12)
        XCTAssertEqual(FilmTone(toe: 1).luma(0.2), 0.2 - FilmTone.rollReach, accuracy: 1e-9)
        XCTAssertEqual(FilmTone(shoulder: 1).luma(0.8), 0.8 - FilmTone.rollReach, accuracy: 1e-9)
        // Toe leaves white alone, Shoulder black.
        XCTAssertEqual(FilmTone(toe: 1).luma(1), 1, accuracy: 1e-12)
        XCTAssertEqual(FilmTone(shoulder: -1).luma(0), 0, accuracy: 1e-12)
        // Headroom keeps the shift at white.
        XCTAssertEqual(FilmTone(whitePoint: 1).luma(1.4), 1.4 - FilmTone.whiteReach, accuracy: 1e-12)
        for tone in [FilmTone(toe: 1, shoulder: 1), FilmTone(toe: -1, shoulder: -1), FilmTone(toe: 1, shoulder: -1, fade: 1, whitePoint: 1)] {
            var last = -1.0
            for i in 0...1000 {
                let v = tone.luma(Double(i) / 1000)
                XCTAssertGreaterThan(v, last, "\(tone) at \(i)")
                last = v
            }
        }
    }

    func testTheLumaPartKeepsColourAndMatchesTheKernel() {
        let tone = FilmTone(toe: 0.6, shoulder: 0.4, fade: 0.5, whitePoint: 0.3)
        var tones = ToneCurves()
        let o = tones.reference(encoded: [0.6, 0.3, 0.15], film: tone)
        XCTAssertEqual(o.x / o.y, 2, accuracy: 1e-9)
        XCTAssertEqual(o.y / o.z, 2, accuracy: 1e-9)
        let grey = tones.reference(encoded: [0.5, 0.5, 0.5], film: tone)
        XCTAssertEqual(grey.x, tone.luma(0.5), accuracy: 0.002)
        XCTAssertEqual(tones.reference(encoded: [0.5, 0.5, 0.5], strength: 0, film: tone), [0.5, 0.5, 0.5])

        // With a Luma curve: film tone first, then the curve.
        tones[.luma] = ColorCurve(points: [.init(x: 0, y: 0), .init(x: 0.5, y: 0.1), .init(x: 1, y: 0)])
        let colours: [SIMD3<Double>] = [[0.05, 0.05, 0.05], [0.8, 0.3, 0.1], [0.1, 0.5, 0.9], [0.97, 0.96, 0.95]]
        for c in colours {
            let image = CIImage(color: CIColor(red: c.x, green: c.y, blue: c.z, colorSpace: SRGB.extended)!)
                .cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
            let px = ZoomedRenderTests.pixels(tones.apply(image, film: tone), image.extent)
            let got = SIMD3(Double(px[0]), Double(px[1]), Double(px[2]))
            let want = tones.reference(encoded: c, film: tone)
            XCTAssertLessThan(simd_length(got - want), 0.01, "\(c): \(got) against \(want)")
        }
        let red = CIImage(color: .red)
        XCTAssertTrue(ToneCurves().apply(red, film: FilmTone(contrast: 1)) === red, "Contrast isn't this pass's")
    }

    /// Contrast turns the codes about the pivot: the pivot's tone stays, the rest move.
    func testContrastTurnsAboutThePivot() throws {
        let stock = try XCTUnwrap(StockLibrary.stock("classic"))
        let input = stock.header.input
        let tone = FilmTone(contrast: 0.8, pivot: 1)
        let atPivot = Float(input.middleGrey * 2)
        let still = stock.render(linear: SIMD3(repeating: atPivot))
        XCTAssertLessThan(simd_length(stock.render(linear: SIMD3(repeating: atPivot), tone: tone) - still), 1e-4)
        let dark = Float(input.middleGrey / 4)
        XCTAssertLessThan(stock.render(linear: SIMD3(repeating: dark), tone: tone).x, stock.render(linear: SIMD3(repeating: dark)).x)
        // Faded by the photo's Intensity.
        XCTAssertEqual(stock.render(linear: SIMD3(repeating: dark), tone: tone.faded(0)),
                       stock.render(linear: SIMD3(repeating: dark)))
        // With the photo's Contrast, still one step: Intensity 0 is the photo's alone.
        XCTAssertEqual(stock.render(linear: SIMD3(repeating: dark), contrast: 0.5, tone: tone.faded(0)),
                       stock.render(linear: SIMD3(repeating: dark), contrast: 0.5))
    }

    func testAVersionWithFilmToneIsFormatThreeAndOthersStayAsTheyWere() throws {
        let plain = StockVersion(stock: UUID(), base: "classic", baseAmount: 1, studio: ColorStudio())
        XCTAssertEqual(plain.format, 1)
        let id = UUID()
        let tone = FilmTone(contrast: 0.3, pivot: -0.5, fade: 0.2)
        let version = StockVersion(stock: id, base: "classic", baseAmount: 1, studio: ColorStudio(), film: tone)
        XCTAssertEqual(version.format, 3)
        XCTAssertEqual(version.parts, ["film tone"])
        let read = try LibraryCoding.decoder().decode(StockVersion.self, from: try LibraryCoding.encoder().encode(version))
        XCTAssertEqual(read.film, tone)
        XCTAssertEqual(StockVersion(stock: id, base: "classic", baseAmount: 1, studio: ColorStudio(), film: read.film).id, version.id)
        XCTAssertNotEqual(version.id, StockVersion(stock: id, base: "classic", baseAmount: 1, studio: ColorStudio()).id)
        // A pivot alone is kept (Contrast at 0 for now), and renders as nothing.
        let pivotOnly = StockVersion(stock: id, base: "classic", baseAmount: 1, studio: ColorStudio(), film: FilmTone(pivot: 1))
        XCTAssertEqual(pivotOnly.film.pivot, 1)
        XCTAssertEqual(FilmTone(pivot: 1).codeStep(span: 10, mid: 0.4).scale, 1)
        // Out of range brought in.
        XCTAssertEqual(StockVersion(stock: id, base: "classic", baseAmount: 1, studio: ColorStudio(),
                                    film: FilmTone(fade: 3, whitePoint: .nan)).film, FilmTone(fade: 1))
    }

    /// An edit on a refined stock carries its film tone to the renderer.
    func testAnEditOnAStockWithFilmTone() throws {
        let tone = FilmTone(contrast: 0.5, toe: 0.5, fade: 0.4)
        let version = StockVersion(stock: UUID(), base: "classic", baseAmount: 1, studio: ColorStudio(), film: tone)
        RefinedStocks.shared.register(version)
        let plain = StockVersion(stock: UUID(), base: "classic", baseAmount: 1, studio: ColorStudio())
        RefinedStocks.shared.register(plain)
        var s = EditSettings()
        s.stock = RefinedStocks.stockID(forVersion: version.id)
        s.stockAmount = 1
        XCTAssertEqual(EditRenderer.refinedStock(s)?.film, tone)
        var p = s
        p.stock = RefinedStocks.stockID(forVersion: plain.id)
        XCTAssertEqual(EditRenderer.refinedStock(p)?.film, FilmTone())
    }
}
