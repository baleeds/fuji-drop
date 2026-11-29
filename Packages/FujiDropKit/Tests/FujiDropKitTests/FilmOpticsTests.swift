import CoreImage
@testable import FujiDropKit
import XCTest

/// Linear RGB of one pixel (x from the left, y from the top) of `image`.
func linearPixel(_ image: CIImage, x: Int, y: Int) -> SIMD3<Float> {
    let e = image.extent
    var px = [Float](repeating: 0, count: 4)
    EditRenderer.context.render(image, toBitmap: &px, rowBytes: 16,
                                bounds: CGRect(x: e.minX + CGFloat(x), y: e.maxY - CGFloat(y) - 1, width: 1, height: 1),
                                format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
    return SIMD3(px[0], px[1], px[2])
}

func flat(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, width: CGFloat = 600, height: CGFloat = 400) -> CIImage {
    CIImage(color: CIColor(red: r, green: g, blue: b, alpha: 1, colorSpace: EditRenderer.linearSRGB)!)
        .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
}

final class FilmOpticsTests: XCTestCase {
    func testSettingsRoundTrip() throws {
        var s = EditSettings()
        s.halation = 0.4
        s.vignette = -0.6
        s.customLook = CustomLookRef(id: "abc123", name: "My LUT")
        XCTAssertEqual(EditSettings.decode(try s.encoded()), s)
        XCTAssertEqual(s.cleared, EditSettings())
    }

    /// A bright area against black: a red-orange glow on the dark side of the edge, fading with
    /// distance; nothing far away.
    func testHalationGlowsRedBesideHighlights() {
        let dark = flat(0, 0, 0, width: 1000, height: 600)
        let bright = flat(1.3, 1.3, 1.3, width: 500, height: 600).transformed(by: CGAffineTransform(translationX: 500, y: 0))
        let image = bright.composited(over: dark)
        let out = FilmOptics.halation(image, amount: 1)
        let near = linearPixel(out, x: 496, y: 300), farther = linearPixel(out, x: 470, y: 300)
        let away = linearPixel(out, x: 20, y: 300)
        XCTAssertGreaterThan(near.x, 0.01)
        XCTAssertGreaterThan(near.x, near.y * 2, "red")
        XCTAssertGreaterThan(near.y, near.z, "orange rather than magenta")
        XCTAssertGreaterThan(near.x, farther.x)
        XCTAssertLessThan(away.x, 0.002)
        // Inside the highlight nothing is added (it would only turn bright areas pink).
        let inside = linearPixel(out, x: 800, y: 300)
        XCTAssertEqual(inside.x, 1.3, accuracy: 0.02)
    }

    func testHalationLeavesMidtonesAlone() {
        let out = linearPixel(FilmOptics.halation(flat(0.18, 0.18, 0.18), amount: 1), x: 300, y: 200)
        XCTAssertEqual(out.x, 0.18, accuracy: 1e-3)
        XCTAssertEqual(out.z, 0.18, accuracy: 1e-3)
    }

    func testVignetteDarkensOrLightensCornersOnly() {
        let grey = flat(0.3, 0.3, 0.3)
        let dark = FilmOptics.vignette(grey, amount: -1), light = FilmOptics.vignette(grey, amount: 1)
        XCTAssertEqual(linearPixel(dark, x: 300, y: 200).y, 0.3, accuracy: 1e-3)
        XCTAssertEqual(linearPixel(dark, x: 0, y: 0).y, 0.3 * Float(pow(2, -1.5)), accuracy: 0.02)
        XCTAssertGreaterThan(linearPixel(light, x: 599, y: 399).y, 0.4)
        // Gradual: halfway along the diagonal it's between the two.
        let mid = linearPixel(dark, x: 105, y: 70).y
        XCTAssertLessThan(mid, 0.3)
        XCTAssertGreaterThan(mid, 0.12)
        XCTAssertEqual(FilmOptics.vignette(grey, amount: 0).extent, grey.extent)
    }

    /// The vignette follows the crop: the cropped picture's corner darkens, though it was the
    /// middle of the frame.
    func testVignetteFollowsTheCrop() {
        var s = EditSettings()
        s.vignette = -1
        s.crop = .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let out = EditRenderer.finish(flat(0.3, 0.3, 0.3), settings: s)
        XCTAssertEqual(out.extent.size, CGSize(width: 300, height: 200))
        XCTAssertLessThan(linearPixel(out, x: 0, y: 0).y, 0.15)
        XCTAssertEqual(linearPixel(out, x: 150, y: 100).y, 0.3, accuracy: 1e-3)
    }
}

final class CubeLUTTests: XCTestCase {
    private func cubeText(size n: Int, title: String? = nil, _ f: (SIMD3<Double>) -> SIMD3<Double> = { $0 }) -> String {
        var lines = ["# test", title.map { "TITLE \"\($0)\"" } ?? "", "LUT_3D_SIZE \(n)", "DOMAIN_MIN 0 0 0", "DOMAIN_MAX 1 1 1"]
        for b in 0..<n { for g in 0..<n { for r in 0..<n {
            let v = f(SIMD3(Double(r), Double(g), Double(b)) / Double(n - 1))
            lines.append(String(format: "%.6f %.6f %.6f", v.x, v.y, v.z))
        } } }
        return lines.joined(separator: "\n")
    }

    func testParsesTitleAndSize() throws {
        let lut = try CubeLUT(text: cubeText(size: 3, title: "Warm Thing"))
        XCTAssertEqual(lut.title, "Warm Thing")
        XCTAssertEqual(lut.size, 3)
        XCTAssertEqual(lut.table.count, 27)
        XCTAssertEqual(lut.table[1], SIMD3(0.5, 0, 0), "red fastest")
    }

    func testRejectsWhatItCantUse() {
        XCTAssertThrowsError(try CubeLUT(text: "LUT_1D_SIZE 2\n0 0 0\n1 1 1")) { XCTAssertEqual($0 as? CubeLUT.ParseError, .oneDimensional) }
        XCTAssertThrowsError(try CubeLUT(text: "LUT_3D_SIZE 2\n0 0 0")) {
            XCTAssertEqual($0 as? CubeLUT.ParseError, .wrongCount(expected: 8, found: 1))
        }
        XCTAssertThrowsError(try CubeLUT(text: cubeText(size: 2).replacingOccurrences(of: "DOMAIN_MAX 1 1 1", with: "DOMAIN_MAX 4 4 4"))) {
            XCTAssertEqual($0 as? CubeLUT.ParseError, .unsupportedDomain)
        }
        XCTAssertThrowsError(try CubeLUT(text: "hello")) { XCTAssertEqual($0 as? CubeLUT.ParseError, .notACube) }
    }

    func testLargeTablesAreResampled() throws {
        let lut = try CubeLUT(text: cubeText(size: 65))
        XCTAssertEqual(lut.size, CubeLUT.resampledSize)
        let n = lut.size
        let i = (20 * n + 7) * n + 30
        XCTAssertEqual(lut.table[i].x, 30 / Float(n - 1), accuracy: 1e-5)
        XCTAssertEqual(lut.table[i].y, 7 / Float(n - 1), accuracy: 1e-5)
        XCTAssertEqual(lut.table[i].z, 20 / Float(n - 1), accuracy: 1e-5)
    }

    func testApplyIdentityAndSwap() throws {
        let image = flat(0.1, 0.3, 0.05)
        let identity = try CubeLUT(text: cubeText(size: 17))
        let same = linearPixel(identity.apply(to: image, amount: 1), x: 10, y: 10)
        XCTAssertEqual(same.x, 0.1, accuracy: 2e-3)
        XCTAssertEqual(same.y, 0.3, accuracy: 3e-3)
        let swap = try CubeLUT(text: cubeText(size: 17) { SIMD3($0.z, $0.y, $0.x) })
        let swapped = linearPixel(swap.apply(to: image, amount: 1), x: 10, y: 10)
        XCTAssertEqual(swapped.x, 0.05, accuracy: 3e-3)
        XCTAssertEqual(swapped.z, 0.1, accuracy: 3e-3)
        let off = linearPixel(swap.apply(to: image, amount: 0), x: 10, y: 10)
        XCTAssertEqual(off.x, 0.1, accuracy: 1e-4)
    }

    func testImportKeepsOneCopyAndRenders() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let looks = CustomLooks(directory: dir.appendingPathComponent("Looks"))
        let file = dir.appendingPathComponent("Teal Orange.cube")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try cubeText(size: 9) { SIMD3($0.z, $0.y, $0.x) }.write(to: file, atomically: true, encoding: .utf8)
        let a = try looks.importCube(from: file), b = try looks.importCube(from: file)
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.name, "Teal Orange")
        XCTAssertEqual(looks.list(), [a])
        XCTAssertEqual(looks.lut(a.id)?.size, 9)
        // A fresh store over the same folder (next launch) finds it.
        XCTAssertNotNil(CustomLooks(directory: looks.directory).lut(a.id))
        looks.remove(a.id)
        XCTAssertEqual(looks.list(), [])
        XCTAssertNil(looks.lut(a.id))
    }
}

final class FilmLookShoulderTests: XCTestCase {
    func testShoulderEasesIntoWhite() {
        let knee = 0.88, end = 1.2
        XCTAssertEqual(FilmLook.shoulderValue(0.5, knee: knee, end: end), 0.5)
        XCTAssertEqual(FilmLook.shoulderValue(knee, knee: knee, end: end), knee, accuracy: 1e-12)
        XCTAssertEqual(FilmLook.shoulderValue(1.5, knee: knee, end: end), 1)
        XCTAssertEqual(FilmLook.shoulderValue(end - 1e-9, knee: knee, end: end), 1, accuracy: 1e-6)
        var previous = 0.0
        for i in 0...200 {
            let v = FilmLook.shoulderValue(Double(i) / 200 * 1.3, knee: knee, end: end)
            XCTAssertGreaterThanOrEqual(v, previous)
            XCTAssertLessThanOrEqual(v, 1)
            previous = v
        }
    }

    func testColourFadesNearWhite() {
        let pale = SIMD3<Double>(1.0, 0.9, 0.82)
        let plain = FilmLook.map(pale, .init(highlightDesaturation: 0, shadowDesaturation: 0))
        let film = FilmLook.map(pale, .init())
        XCTAssertLessThan(film.x - film.z, plain.x - plain.z)
    }
}
