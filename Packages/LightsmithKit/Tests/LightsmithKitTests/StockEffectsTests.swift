import XCTest
@testable import LightsmithKit

/// A refined stock's own starting effects (docs/STOCK-REFINERY-PLAN.md, milestone 6).
final class StockEffectsTests: XCTestCase {
    func testARefinedStockStartsPhotosOnItsOwnEffectsElseItsBases() throws {
        let base = try XCTUnwrap(StockLibrary.stock("classic"))
        let plain = StockVersion(stock: UUID(), base: base.id, baseAmount: 1, studio: ColorStudio())
        XCTAssertNil(plain.effects)
        XCTAssertEqual(plain.startingEffects, base.header.effects)
        XCTAssertEqual(plain.format, 1, "no effects: stored as before")

        let own = FilmEffects(grain: 0.5, grainSize: 0.8, halation: 0.3)
        let version = StockVersion(stock: UUID(), base: base.id, baseAmount: 1, studio: ColorStudio(), effects: own)
        XCTAssertEqual(version.format, StockVersion.currentFormat)
        XCTAssertEqual(version.parts, ["effects"])
        XCTAssertEqual(version.startingEffects, own)
        XCTAssertNotEqual(version.id, plain.id)
        let read = try LibraryCoding.decoder().decode(StockVersion.self, from: try LibraryCoding.encoder().encode(version))
        XCTAssertEqual(read.effects, own)
        XCTAssertEqual(read.id, version.id)

        RefinedStocks.shared.register(version)
        var s = EditSettings()
        s.grain = 0.1
        let picked = StockChoice.refined(version.id).applied(to: s)
        XCTAssertEqual(picked.grain, 0.5)
        XCTAssertEqual(picked.grainSize, 0.8)
        XCTAssertEqual(picked.halation, 0.3)
    }

    func testEffectsOutOfRangeAreBroughtIn() {
        let e = FilmEffects(grain: 2, grainSize: .nan, halation: -1)
        XCTAssertEqual(e, FilmEffects(grain: 1, grainSize: EditSettings.defaultGrainSize, halation: 0))
        let read = try? LibraryCoding.decoder().decode(FilmEffects.self, from: Data(#"{"grain":5,"grainSize":0.2,"halation":-3}"#.utf8))
        XCTAssertEqual(read, FilmEffects(grain: 1, grainSize: 0.2, halation: 0), "clamped as read")
    }
}
