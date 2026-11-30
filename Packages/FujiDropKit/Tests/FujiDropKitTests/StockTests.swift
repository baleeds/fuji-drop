import CoreImage
import CoreImage.CIFilterBuiltins
@testable import FujiDropKit
import XCTest

/// Film engine M0 gate (`docs/FILM-PLAN.md`): the bundled stock file loads, and its table, read
/// on the CPU and by Core Image's cube, reproduces the full spektrafilm simulation on a patch
/// set to ΔE2000 < 1. The patches come from `python -m filmstocks fixture portra400`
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
        XCTAssertEqual(stock.cubeData.count, 48 * 48 * 48 * 16)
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
        XCTAssertEqual(ColourMaths.luminance(stock.render(linear: SIMD3(repeating: 0.18))), 0.18, accuracy: 0.005)
        var last = -Double.infinity
        for i in 0...140 {
            let stops = Float(i) / 10 - 8
            let y = ColourMaths.luminance(stock.render(linear: SIMD3(repeating: 0.18 * pow(2, stops))))
            XCTAssertGreaterThanOrEqual(y, last - 5e-4, "grey axis at \(stops) stops")
            last = y
        }
    }

    func testCPUMatchesSimulation() throws {
        let stock = try FilmStock.bundled("portra400")
        let f = try fixture("portra400")
        assertMatches(f.patches.map { stock.render(linear: $0.linear) }, f, "CPU")
    }

    /// The table through `CIColorCube` (log codes in, display sRGB out, no colour matching). The
    /// log encode is the CPU's here; the GPU encode arrives with the render path (M2).
    func testCoreImageCubeMatchesSimulation() throws {
        let stock = try FilmStock.bundled("portra400")
        let f = try fixture("portra400")
        let w = f.patches.count
        let codes = f.patches.flatMap { p -> [Float] in [stock.code(p.linear.x), stock.code(p.linear.y), stock.code(p.linear.z), 1] }
        let input = CIImage(bitmapData: codes.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: w * 16,
                            size: CGSize(width: w, height: 1), format: .RGBAf, colorSpace: nil)
        let cube = CIFilter.colorCube()
        cube.inputImage = input
        cube.cubeDimension = Float(stock.size)
        cube.cubeData = stock.cubeData
        let px = EditRenderer.rgbaFloats(try XCTUnwrap(cube.outputImage), bounds: CGRect(x: 0, y: 0, width: w, height: 1),
                                         colorSpace: nil)
        assertMatches((0..<w).map { SIMD3(px[$0 * 4], px[$0 * 4 + 1], px[$0 * 4 + 2]) }, f, "Core Image")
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
        for (from, to) in [("\"size\": 48", "\"size\": 3000000"), ("\"middleGrey\": 0.18", "\"middleGrey\": -0.18"),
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
