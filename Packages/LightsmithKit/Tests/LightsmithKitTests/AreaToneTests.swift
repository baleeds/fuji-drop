import CoreImage
import XCTest
@testable import LightsmithKit

final class AreaToneTests: XCTestCase {
    static var stock: FilmStock { StockLibrary.standard! }
    static var mid: Float { Float(stock.header.input.middleGrey) }

    /// 256 × 160, linear: the stock's mid-grey, the right quarter `depth` stops darker with a
    /// stripe ½ stop up and ½ down every 8 columns (its texture). Rows top first.
    static func frame(depth: Double = 2.5, stripes: Bool = true) -> (CIImage, (Int, Int) -> Float) {
        let w = 256, h = 160
        func value(_ x: Int, _ y: Int) -> Float {
            guard x >= 192 else { return mid }
            return mid * Float(pow(2, -depth)) * (!stripes ? 1 : (x / 8) % 2 == 0 ? Float(pow(2, 0.5)) : Float(pow(2, -0.5)))
        }
        var px = [Float](repeating: 1, count: w * h * 4)
        for y in 0..<h { for x in 0..<w { for c in 0..<3 { px[(y * w + x) * 4 + c] = value(x, y) } } }
        let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
        let image = CIImage(bitmapData: data, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf,
                            colorSpace: EditRenderer.linearSRGB)
        return (image, value)
    }

    /// `depth` stops dark, through Darks at `darks` (nil: Auto's, `autoDarks`), guided by the
    /// frame without its stripes.
    static func toned(depth: Double, darks: Double? = nil) -> (out: [Float], value: (Int, Int) -> Float) {
        let (image, value) = frame(depth: depth)
        let (flat, _) = frame(depth: depth, stripes: false)
        let guide = flat.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)])
        let amount = darks ?? AreaTone.autoDarks(AreaTone.Levels(image), picture: .init(stock: stock))
        let out = AreaTone.apply(image, shadows: -amount, picture: .init(stock: stock), guide: guide, shift: 0)
        return (EditRenderer.rgbaFloats(out, bounds: image.extent, colorSpace: EditRenderer.linearSRGB), value)
    }

    func testDarkAreasGoDownWholeToTheTargetDepthAndKeepTheirDetail() throws {
        let (px, value) = Self.toned(depth: 2.2)
        func stops(_ x: Int, _ y: Int) -> Double { log2(Double(px[(y * 256 + x) * 4 + 1]) / Double(value(x, y))) }
        // The grey: (nearly) untouched.
        XCTAssertEqual(stops(40, 80), 0, accuracy: 0.06)
        // The dark quarter, 2.2 stops under in light, goes down until the picture shows it about
        // `targetDepth` under the grey (less where the grid's smoothing mixes in a little grey).
        let a = stops(231, 80), b = stops(232, 80)
        let out = AreaTone.outputCurve(.init(stock: Self.stock))
        XCTAssertGreaterThan(out(0) - out(-2.2), 2.2, "the stock already deepens it")
        XCTAssertLessThan((a + b) / 2, -0.05, "it moved")
        XCTAssertEqual(out(0) - out(-2.2 + (a + b) / 2), AreaTone.targetDepth, accuracy: 0.5)
        // Neighbouring stripes (a stop apart, columns side by side) take one gain, by the guide:
        // the texture stays. (Across the area the gain eases between tiles: area scale.)
        XCTAssertEqual(a, b, accuracy: 0.02)
    }

    /// Held (the Subject and people), the darkening is held back by the share.
    func testHeldAreasKeepTheirLevel() {
        let (image, value) = Self.frame(depth: 2.2)
        let hold = CIImage(color: .white).cropped(to: CGRect(x: 192, y: 0, width: 64, height: 160))
            .composited(over: CIImage(color: .black).cropped(to: image.extent))
        func at(_ share: Double) -> Double {
            let out = AreaTone.apply(image, shadows: -1, picture: .init(stock: Self.stock), hold: hold, holdShare: share)
            let px = EditRenderer.rgbaFloats(out, bounds: image.extent, colorSpace: EditRenderer.linearSRGB)
            return log2(Double(px[(80 * 256 + 231) * 4 + 1]) / Double(value(231, 80)))
        }
        XCTAssertLessThan(at(0), -0.05)
        XCTAssertEqual(at(1), 0, accuracy: 0.01)
        XCTAssertEqual(at(0.5), at(0) / 2, accuracy: 0.02)
    }

    /// Auto leaves a frame already that deep (Darks 0); Darks set by hand still deepens it.
    func testFramesAlreadyDeepTakeNoAutoDarksButTheSliderStillWorks() {
        let (image, _) = Self.frame(depth: 6)
        XCTAssertEqual(AreaTone.autoDarks(AreaTone.Levels(image), picture: .init(stock: Self.stock)), 0)
        let (px, value) = Self.toned(depth: 6, darks: 1)
        XCTAssertLessThan(log2(Double(px[(80 * 256 + 228) * 4 + 1]) / Double(value(228, 80))), -0.3)
    }

    /// Darks is a strength: half as much moves dark areas half as far (in stops).
    func testDarksIsAStrength() {
        func stops(_ d: Double) -> Double {
            let (px, value) = Self.toned(depth: 2.2, darks: d)
            return log2(Double(px[(80 * 256 + 231) * 4 + 1]) / Double(value(231, 80)))
        }
        XCTAssertLessThan(stops(0.5), -0.3)
        // Under the floor (`AreaTone.floor`, which full strength reaches here).
        XCTAssertEqual(stops(0.25), stops(0.5) / 2, accuracy: 0.02)
    }

    /// The bright side: an area near white (the right quarter `bright` stops over the grey) comes
    /// down whole, keeping its stripes, to `headroom` under white; the grey stays.
    func testBrightAreasComeDownWholeUnderWhite() {
        let bright = 2.6
        let (image, value) = Self.frame(depth: -bright)
        let (flat, _) = Self.frame(depth: -bright, stripes: false)
        let guide = flat.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)])
        let out = AreaTone.apply(image, shadows: 0, highlights: -1, picture: .init(stock: Self.stock), guide: guide, shift: 0)
        let px = EditRenderer.rgbaFloats(out, bounds: image.extent, colorSpace: EditRenderer.linearSRGB)
        func stops(_ x: Int) -> Double { log2(Double(px[(80 * 256 + x) * 4 + 1]) / Double(value(x, 80))) }
        XCTAssertEqual(stops(40), 0, accuracy: 0.02)
        let a = stops(231), b = stops(232)
        XCTAssertLessThan((a + b) / 2, -0.1, "it came down")
        XCTAssertGreaterThan((a + b) / 2, -(bright - AreaTone.knee) - 0.05, "not under a knee over the middle")
        XCTAssertEqual(a, b, accuracy: 0.02, "its stripes keep their contrast")
    }

    /// A frame bright throughout (its middle near white) is Exposure's: left.
    func testBrightFramesAreLeft() {
        let w = 64, h = 40
        let v = Float(Self.stock.header.input.middleGrey) * 5
        let px = [Float](repeating: v, count: w * h * 4)
        let image = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: w * 16,
                            size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
        let out = AreaTone.apply(image, shadows: 0, highlights: -1, picture: .init(stock: Self.stock))
        let o = EditRenderer.rgbaFloats(out, bounds: image.extent, colorSpace: EditRenderer.linearSRGB)
        XCTAssertEqual(Double(o[(20 * w + 32) * 4 + 1] / v), 1, accuracy: 0.01)
    }

    /// New edits act on the areas; saved as version 37 only when Shadows or Highlights do;
    /// earlier edits keep the neighbourhood.
    func testNewEditsActOnTheAreasAndSaveAs37OnlyWhenUsed() throws {
        var s = EditSettings()
        s.areaTone = true
        XCTAssertLessThan(s.forStorage.version, EditSettings.areaToneVersion, "nothing on the areas yet")
        s.shadows = -0.4
        XCTAssertEqual(s.forStorage.version, EditSettings.areaToneVersion)
        let back = try JSONDecoder().decode(EditSettings.self, from: try s.encoded())
        XCTAssertTrue(back.areaTone)
        XCTAssertFalse(try JSONDecoder().decode(EditSettings.self, from: try EditSettings().encoded()).areaTone)
    }

    /// Shadows positive lifts a dark area as a whole, its stripes kept, the grey left; the
    /// lift fades out toward the photo's black.
    func testLiftingRaisesDarkAreasWhole() {
        let (image, value) = Self.frame(depth: 3)
        let (flat, _) = Self.frame(depth: 3, stripes: false)
        let guide = flat.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)])
        func stops(_ black: Double, _ x: Int) -> Double {
            let out = AreaTone.apply(image, shadows: 1, picture: .init(stock: Self.stock), guide: guide, shift: 0, black: black)
            let px = EditRenderer.rgbaFloats(out, bounds: image.extent, colorSpace: EditRenderer.linearSRGB)
            return log2(Double(px[(80 * 256 + x) * 4 + 1]) / Double(value(x, 80)))
        }
        XCTAssertEqual(stops(-8, 40), 0, accuracy: 0.1, "the grey")
        let (a, b) = (stops(-8, 231), stops(-8, 232))
        XCTAssertGreaterThan((a + b) / 2, 0.4, "lifted")
        XCTAssertEqual(a, b, accuracy: 0.03, "its stripes keep their contrast")
        XCTAssertEqual(stops(0, 231), 0, accuracy: 0.01, "at the photo's black, kept")
    }

    /// The levels kept in the analysis (halved from its 512 px) read as the light does: one grid.
    func testLevelsFromTheAnalysisMatchTheLight() {
        let (image, _) = Self.frame(depth: 2.2)
        let big = image.transformed(by: CGAffineTransform(scaleX: 2, y: 2))
        let px = EditRenderer.rgbaFloats(big, bounds: big.extent, colorSpace: EditRenderer.linearSRGB)
        let luma = (0..<(512 * 320)).map { i in Float(SRGB.luma(Double(px[i * 4]), Double(px[i * 4 + 1]), Double(px[i * 4 + 2]))) }
        let kept = AreaTone.Levels(luma: luma, width: 512, height: 320)
        XCTAssertEqual(kept.width, 256)
        let picture = AreaTone.Picture(stock: Self.stock)
        let a = AreaTone.grid(kept, picture: picture, shadows: -1), b = AreaTone.grid(AreaTone.Levels(image), picture: picture, shadows: -1)
        XCTAssertEqual(a.pivot, b.pivot, accuracy: 0.05)
        XCTAssertEqual(AreaTone.autoDarks(kept, picture: picture), AreaTone.autoDarks(AreaTone.Levels(image), picture: picture), accuracy: 0.07)
    }

    func testNothingAtZero() {
        let (image, _) = Self.frame()
        XCTAssertTrue(AreaTone.apply(image, shadows: 0, picture: .init(stock: Self.stock)) === image)
    }

    /// Show Tone Map: Change tints what Shadows darkens blue and leaves the rest clear; Areas
    /// draws each area at its brightness, the dark zone blue.
    func testToneMapShowsTheChangeAndTheAreas() throws {
        let (image, _) = Self.frame(depth: 2.2)
        let e = image.extent
        let out = AreaTone.apply(image, shadows: -1, picture: .init(stock: Self.stock))
        let change = try XCTUnwrap(AreaTone.change(from: image, to: out))
        let c = EditRenderer.rgbaFloats(change, bounds: e, colorSpace: EditRenderer.linearSRGB)
        func at(_ px: [Float], _ x: Int, _ k: Int) -> Float { px[(80 * 256 + x) * 4 + k] }
        // The grey moves a little (the soft knee's tail, under a tenth of a stop), the dark quarter far.
        XCTAssertLessThan(at(c, 40, 3), 0.25, "the grey: faint")
        XCTAssertGreaterThan(at(c, 231, 3), 0.6, "the dark quarter: strong")
        XCTAssertGreaterThan(at(c, 231, 2), at(c, 231, 0), "darkened: blue")

        let map = try XCTUnwrap(AreaTone.areaMap(image, shadows: 0, highlights: 0, picture: .init(stock: Self.stock)))
        let m = EditRenderer.rgbaFloats(map, bounds: e, colorSpace: EditRenderer.linearSRGB)
        XCTAssertEqual(at(m, 40, 3), 1, accuracy: 0.001, "opaque")
        XCTAssertEqual(at(m, 40, 0), at(m, 40, 2), accuracy: 0.02, "the middle area: grey")
        XCTAssertGreaterThan(at(m, 236, 2), at(m, 236, 0) * 2, "the dark area: blue")
        XCTAssertLessThan(at(m, 236, 1) + at(m, 236, 2), at(m, 40, 1) + at(m, 40, 2), "and darker")
        // Darks on: the dark area drawn darker still.
        let deeper = try XCTUnwrap(AreaTone.areaMap(image, shadows: -1, highlights: 0, picture: .init(stock: Self.stock)))
        let d = EditRenderer.rgbaFloats(deeper, bounds: e, colorSpace: EditRenderer.linearSRGB)
        XCTAssertLessThan(at(d, 236, 2), at(m, 236, 2) * 0.9)
    }
}
