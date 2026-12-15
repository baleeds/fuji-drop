import CoreImage
import CryptoKit
import CoreImage.CIFilterBuiltins
@testable import LightsmithKit
import simd
import XCTest

/// Film engine M0 and M2 (`docs/FILM-PLAN.md`): the bundled stock files load, and their tables,
/// read on the CPU and through the editor's Core Image path, reproduce the reference on a patch
/// set to ΔE2000 < 1: the full spektrafilm simulation for Portra 400, the measured model of Core
/// Image's default render for Standard. The patches come from `python -m filmstocks fixture`
/// (tools/film-stocks).
final class StockTests: XCTestCase {
    struct Fixture: Decodable {
        struct Patch: Decodable {
            let linear: SIMD3<Float>
            let display: SIMD3<Float>
        }
        let stock: String
        let patches: [Patch]
    }

    func fixture(_ id: String) throws -> Fixture {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "stock-\(id)-patches", withExtension: "json",
                                                  subdirectory: "Fixtures"))
        let f = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        XCTAssertEqual(f.stock, id)
        XCTAssertGreaterThanOrEqual(f.patches.count, 250)
        return f
    }

    /// Each rendered colour against the simulation's: ΔE2000 under 1 everywhere, 0.3 on average.
    func assertMatches(_ rendered: [SIMD3<Float>], _ f: Fixture, _ label: String,
                       file: StaticString = #filePath, line: UInt = #line) {
        let errors = zip(rendered, f.patches).map { ColourMaths.deltaE2000($0, $1.display) }
        let mean = errors.reduce(0, +) / Double(errors.count), worst = errors.max() ?? .infinity
        print("StockTests \(label): ΔE2000 mean \(mean), max \(worst) over \(errors.count) patches")
        XCTAssertLessThan(worst, 1, file: file, line: line)
        XCTAssertLessThan(mean, 0.3, file: file, line: line)
    }

    /// `file` with its header JSON rewritten by `edit`.
    static func withHeader(_ file: Data, _ edit: (String) -> String) -> Data {
        let length = Int(UInt32(littleEndian: file.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }))
        let header = Data(edit(String(decoding: file[8..<(8 + length)], as: UTF8.self)).utf8)
        var out = Data("STOK".utf8)
        withUnsafeBytes(of: UInt32(header.count).littleEndian) { out.append(contentsOf: $0) }
        return out + header + file[(8 + length)...]
    }

    func testBundledPortraLoads() throws {
        let stock = try FilmStock.bundled("portra400")
        XCTAssertEqual(stock.id, "portra400")
        XCTAssertEqual(stock.name, "Portra 400")
        XCTAssertEqual(stock.header.print, "kodak_portra_endura")
        XCTAssertFalse(stock.header.isSlide)
        XCTAssertEqual(stock.size, 48)
        XCTAssertEqual(stock.coarse.count, 48 * 48 * 48 * 16)
        XCTAssertEqual(stock.outputRange, 0...1)
        XCTAssertEqual(stock.header.input.minStops, -8)
        XCTAssertEqual(stock.header.input.maxStops, 6)
        XCTAssertTrue(stock.header.attribution.contains("spektrafilm"))
        XCTAssertTrue(stock.header.attribution.contains("CC BY-SA 4.0"))
        XCTAssertNotNil(FilmStock.bundledFile("SPEKTRAFILM_LICENSE", extension: "txt"))
        XCTAssertNotNil(FilmStock.bundledFile("CHANGELOG", extension: "txt"))
    }

    /// Mid-grey light comes out as display mid-grey, and the grey axis only ever gets brighter
    /// (up to one half-float step near white, 2⁻¹¹ ≈ 4.9e-4).
    func testGreyAxis() throws {
        let stock = try FilmStock.bundled("portra400")
        let grey = Float(stock.header.input.middleGrey)
        XCTAssertEqual(ColourMaths.luminance(stock.render(linear: SIMD3(repeating: grey))), 0.18, accuracy: 0.005)
        var last = -Double.infinity
        for i in 0...140 {
            let stops = Float(i) / 10 - 8
            let y = ColourMaths.luminance(stock.render(linear: SIMD3(repeating: grey * pow(2, stops))))
            XCTAssertGreaterThanOrEqual(y, last - 5e-4, "grey axis at \(stops) stops")
            last = y
        }
    }

    func testCPUMatchesSimulation() throws {
        let stock = try FilmStock.bundled("portra400")
        let f = try fixture("portra400")
        assertMatches(f.patches.map { stock.render(linear: $0.linear) }, f, "CPU")
    }

    /// The render path the editor uses (`FilmStock.render`: log encode by `CIColorCurves`, the
    /// table by two `CIColorCube` lookups, coarse + fine, half-float working format) against the reference,
    /// for each bundled stock.
    func testCoreImageRenderMatchesReference() throws {
        for id in ["portra400", "standard"] {
            let stock = try XCTUnwrap(StockLibrary.stock(id))
            let f = try fixture(id)
            assertMatches(Self.render(f.patches.map(\.linear)) { stock.render($0) }, f, "Core Image \(id)")
        }
    }

    /// Intensity mixes the stock's display values with Standard's: 0 is Standard, 1 the stock,
    /// and between them the mix of their encoded values.
    func testIntensityMixesWithStandard() throws {
        let portra = try XCTUnwrap(StockLibrary.stock("portra400")), standard = try XCTUnwrap(StockLibrary.standard)
        let light = try fixture("portra400").patches.map(\.linear)
        let a = Self.render(light) { standard.render($0) }, b = Self.render(light) { portra.render($0) }
        for (amount, want) in [(0.0, a), (1.0, b), (0.3, zip(a, b).map { 0.7 * $0 + 0.3 * $1 })] {
            let got = Self.render(light) { portra.render($0, amount: amount, standard: standard) }
            let worst = zip(got, want).map { simd_reduce_max(abs($0 - $1)) }.max() ?? .infinity
            XCTAssertLessThan(worst, 2e-3, "amount \(amount)")
        }
    }

    /// A built-in stock never changes (owner, Dec 15, 2026): refined stocks and edits name it by id
    /// and must render the same in every app. A retuned stock ships under a new id, as a new
    /// file; one is never removed. Each file's SHA-256, pinned when it was added.
    static let pinnedStocks: [String: String] = [
        "c200": "8c504563c164d6554f78350765f5e7e83d62c69cec6c2b2142911459e62718aa",
        "classic": "3a89c8d40d619bb9d84d38b9c80aa4ec493c8409cf7dd1bbd5238141671e5e9d",
        "ektachrome100": "221107fa52c327620662492c1fe420aaa34a414c435749ff9655ceca7f886ba3",
        "ektar100": "065864d6b30bf86387d3b0826121b7b236a4bc17d627ed347a587ec2bcf05837",
        "gold200": "3902bf3b47828a752055e51d128983715e42ac02f0d32ceb5f0f6d49952c4212",
        "kodachrome64": "f7bcfe531eb1bcde144cb86cd07b96c5c427abf3eb87c08893ba62268d7dc4a0",
        "portra160": "86b230d70bfb2b7cde0ec5f8514931da94b49b6b06b897bb339bf27ab6a9b4e0",
        "portra400": "77c799bb5a7403afb68ef4fe1f98c1cab24acaecff4d35187697f096dcf840f8",
        "portra800": "281bfcbd9e922bee0559da14e471e1a22771baaaf06949829ab48cf3c9a8a8b9",
        "pro400h": "5cc2f3f098ccf61fdbfd0fd7e83501bc3cdc05ac8aace2a567520fe540bb79a8",
        "provia100f": "1f554490baeb2b0759369ce53ce97c65354f485725da41c4c4df4e4ee1115eb0",
        "standard": "caeb062e1180d404953d7d812866f49f3b7ccb83bb3bb7518b3bb997bdf0823e",
        "superia400": "6d7395ec21de013b51ed7adba8905597701a7ec6443d7976c257e55122c57ecc",
        "ultramax400": "3438a7cd6eda7da05d86439e1305de05b16f4228e81405174677002d1d314057",
        "velvia100": "bad79e6d2728565214bb8285d7e1d255a0cd4e1b5ba9562e690fd21a585e9d7d",
        "vision3_250d": "2df93bc38162a0fc4d942b13976a467336f36f735b346f07f7843bdbd04054b1",
        "vision3_500t": "e89dd9a12b43988881349e701b34f317911eae3bc16901cedf742640ced60789",
    ]

    func testBuiltInStocksNeverChange() throws {
        var found: [String: String] = [:]
        for url in StockLibrary.files {
            let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
            found[url.deletingPathExtension().lastPathComponent] = digest
        }
        for (id, pinned) in Self.pinnedStocks {
            XCTAssertNotNil(found[id], "\(id).stock was removed: edits and refined stocks on it would open read-only")
            if let digest = found[id] {
                XCTAssertEqual(digest, pinned, "\(id).stock changed: a built-in stock never changes; ship it under a new id")
            }
        }
        for id in Set(found.keys).subtracting(Self.pinnedStocks.keys) {
            XCTFail("\(id).stock is new: pin its SHA-256 (\(found[id]!)) in StockTests.pinnedStocks")
        }
    }

    func testLibraryListsStandardFirst() throws {
        let ids = StockLibrary.all.map(\.id)
        XCTAssertEqual(Array(ids.prefix(2)), [StockLibrary.standardID, "classic"])
        XCTAssertTrue(ids.contains("portra400"))
        let standard = try XCTUnwrap(StockLibrary.standard)
        XCTAssertTrue(standard.header.isStandard)
        XCTAssertFalse(standard.header.isSlide)
        XCTAssertNil(standard.header.film)
        // Apple's curve lifts mid-grey about a stop (the film stocks keep it at 0.18).
        XCTAssertEqual(log2(ColourMaths.luminance(standard.render(linear: SIMD3(repeating: 0.18))) / 0.18), 1.06, accuracy: 0.05)
    }

    /// M7's first set: every stock loads, the negatives print their own mid-grey at mid-grey
    /// luminance (0.18), carry an exposure offset (input mid-grey under 0.18) and start with
    /// grain and halation; slides have no paper; Standard has no effects.
    func testFirstSetLoads() throws {
        let ids = Set(StockLibrary.all.map(\.id))
        let expected: Set = ["standard", "classic", "portra160", "portra400", "portra800", "ektar100", "gold200", "ultramax400",
                             "pro400h", "c200", "superia400", "vision3_250d", "vision3_500t", "kodachrome64",
                             "ektachrome100", "provia100f", "velvia100"]
        XCTAssertEqual(ids, expected)
        XCTAssertNil(try XCTUnwrap(StockLibrary.standard).header.effects)
        XCTAssertEqual(try XCTUnwrap(StockLibrary.standard).name, "Neutral")
        for stock in StockLibrary.all where !stock.header.isStandard {
            let h = stock.header
            XCTAssertLessThan(h.input.middleGrey, 0.18, h.id)
            let effects = try XCTUnwrap(h.effects, h.id)
            XCTAssertGreaterThan(effects.grain, 0, h.id)
            XCTAssertEqual(h.isSlide, ["kodachrome64", "ektachrome100", "provia100f", "velvia100"].contains(h.id), h.id)
            let grey = ColourMaths.luminance(stock.render(linear: SIMD3(repeating: Float(h.input.middleGrey))))
            if h.isSlide {
                // The slides' lab contrast turns about Standard's on-screen mid-grey, so their own
                // moves (darker); their brightness is held by the exposure offset
                // (`FilmPathProbeTests.testStartingExposureMatchesCameraJPEG`).
                XCTAssertEqual(grey, 0.14, accuracy: 0.03, h.id)
            } else {
                XCTAssertEqual(grey, 0.18, accuracy: 0.005, h.id)
            }
        }
    }

    /// Classic: Neutral's render, softer, warmer and more colourful. Neutral's black offset and
    /// encoding, a slightly brighter input mid-grey (its exposure offset, −0.11: the softer curve
    /// reads brighter), the same grey at its own mid-grey, no effects, an Intensity of its own.
    func testClassicIsAWarmerNeutral() throws {
        let neutral = try XCTUnwrap(StockLibrary.standard), classic = try XCTUnwrap(StockLibrary.stock("classic"))
        XCTAssertTrue(classic.header.isStandard)
        XCTAssertFalse(classic.header.isSlide)
        XCTAssertEqual(classic.header.input.minStops, neutral.header.input.minStops)
        XCTAssertEqual(classic.header.input.maxStops, neutral.header.input.maxStops)
        XCTAssertEqual(log2(neutral.header.input.middleGrey / classic.header.input.middleGrey), -0.11, accuracy: 1e-3)
        XCTAssertEqual(classic.header.blackOffset, neutral.header.blackOffset)
        XCTAssertNil(classic.header.effects)
        XCTAssertNil(classic.header.exposureConstant, "edits start at Neutral's")
        XCTAssertNotNil(StockChoice.stock("classic").intensity)
        let n = neutral.render(linear: SIMD3(repeating: 0.18))
        let c = classic.render(linear: SIMD3(repeating: Float(classic.header.input.middleGrey)))
        XCTAssertEqual(ColourMaths.luminance(c), ColourMaths.luminance(n), accuracy: 0.005)
        XCTAssertGreaterThan(c.x - c.z, 0.02, "warmer")
        let shadow = { (s: FilmStock) in ColourMaths.luminance(s.render(linear: SIMD3(repeating: Float(s.header.input.middleGrey / 8)))) }
        XCTAssertGreaterThan(shadow(classic), shadow(neutral), "softer: shadows lifted")
    }

    /// Picking a stock starts its grain and halation at the stock's; picking the one already
    /// chosen keeps what was set; Standard and custom stocks have none.
    func testPickingAStockStartsItsEffects() throws {
        var s = EditSettings()
        s.grain = 0.9
        let vision = StockChoice.stock("vision3_500t").applied(to: s)
        let effects = try XCTUnwrap(StockLibrary.stock("vision3_500t")?.header.effects)
        XCTAssertEqual(vision.grain, effects.grain)
        XCTAssertEqual(vision.grainSize, effects.grainSize)
        XCTAssertEqual(vision.halation, effects.halation)
        var tuned = vision
        tuned.grain = 0.05
        XCTAssertEqual(StockChoice.stock("vision3_500t").applied(to: tuned).grain, 0.05, "same choice: kept")
        let standard = StockChoice.stock(StockLibrary.standardID).applied(to: tuned)
        XCTAssertEqual([standard.grain, standard.halation], [0, 0])
        XCTAssertEqual(StockChoice.custom(CustomLookRef(id: "a", name: "A")).applied(to: tuned).halation, 0)
    }

    /// Linear sRGB colours as a one-row picture through `body`, read back as display sRGB
    /// (encoded, extended: mirrored below 0, unclamped above 1).
    static func render(_ linear: [SIMD3<Float>], _ body: (CIImage) -> CIImage) -> [SIMD3<Float>] {
        let w = linear.count
        let rgba = linear.flatMap { c -> [Float] in [c.x, c.y, c.z, 1] }
        let input = CIImage(bitmapData: rgba.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: w * 16,
                            size: CGSize(width: w, height: 1), format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
        let px = EditRenderer.rgbaFloats(body(input), bounds: CGRect(x: 0, y: 0, width: w, height: 1), colorSpace: SRGB.extended)
        return (0..<w).map { SIMD3(px[$0 * 4], px[$0 * 4 + 1], px[$0 * 4 + 2]) }
    }

    func testRejectsWhatItCantUse() throws {
        let good = try Data(contentsOf: try XCTUnwrap(FilmStock.bundledFile("portra400", extension: "stock")))
        func error(_ data: Data) -> FilmStock.LoadError? {
            do { _ = try FilmStock(data: data); return nil } catch { return error as? FilmStock.LoadError }
        }
        XCTAssertEqual(error(Data("hello".utf8)), .notAStock)
        XCTAssertEqual(error(good.dropLast(2)), .wrongTableSize(expected: 48 * 48 * 48 * 6, found: 48 * 48 * 48 * 6 - 2))
        XCTAssertEqual(error(Self.withHeader(good) { $0.replacingOccurrences(of: "\"name\"", with: "\"nom\"") }), .badHeader)
        XCTAssertEqual(error(Self.withHeader(good) { $0.replacingOccurrences(of: "\"format\": 1", with: "\"format\": 0") }),
                       .unsupportedFormat(0))
        // Damaged or hostile headers are refused, never trusted (a huge size would overflow size³).
        for (from, to) in [("\"size\": 48", "\"size\": 3000000"), ("\"middleGrey\": 0.", "\"middleGrey\": -0."),
                           ("\"maxStops\": 6.0", "\"maxStops\": -9.0")] {
            XCTAssertEqual(error(Self.withHeader(good) { $0.replacingOccurrences(of: from, with: to) }), .unsupportedInput, to)
        }
        // A newer format reads as newer, even when the rest of its header means nothing here.
        XCTAssertEqual(error(Self.withHeader(good) {
            $0.replacingOccurrences(of: "\"format\": 1", with: "\"format\": 9")
                .replacingOccurrences(of: "\"size\": 48", with: "\"size\": \"big\"")
        }), .unsupportedFormat(9))
        XCTAssertThrowsError(try FilmStock.bundled("no-such-stock")) {
            XCTAssertEqual($0 as? FilmStock.LoadError, .notBundled("no-such-stock"))
        }
    }
}
