import CoreImage
@testable import FujiDropKit
import XCTest

final class FilmLookTests: XCTestCase {
    func testSettingsRoundTrip() throws {
        var s = EditSettings()
        s.look = .film(.negative)
        s.lookAmount = 0.6
        XCTAssertEqual(EditSettings.decode(try s.encoded()), s)
        XCTAssertNil(EditSettings().look)
        XCTAssertEqual(EditSettings().lookAmount, 1)
    }

    /// Versions 6 and 7 only added fields, so a version-5 edit opens as the current one; Reset
    /// clears the look.
    func testVersionFiveOpensAsCurrentAndClearedDropsLook() {
        let old = EditSettings.decode(Data(#"{"version":5,"exposure":0.5}"#.utf8))
        XCTAssertEqual(old?.version, EditSettings.currentVersion)
        XCTAssertNil(old?.look)
        var s = EditSettings()
        s.look = .film(.mono)
        s.lookAmount = 0.3
        XCTAssertNil(s.cleared.look)
        XCTAssertEqual(s.cleared.lookAmount, 1)
    }

    /// A look this app doesn't know comes from a newer app: the edit isn't opened as ours.
    func testUnknownLookIsRejected() {
        XCTAssertNil(EditSettings.decode(Data(#"{"version":8,"look":"someFutureLook"}"#.utf8)))
    }

    /// Fading by mixing the pictures before and after the full table (in its space) gives what
    /// the faded table itself does: the table needn't be rebuilt per amount.
    func testMixingMatchesTheFadedTable() {
        let image = flat(0.12, 0.35, 0.06, width: 8, height: 8)
        for (look, amount) in [(FilmLook.slide, 0.5), (.negative, 0.3), (.mono, 0.8)] {
            let mixed = linearPixel(look.apply(to: image, amount: amount), x: 4, y: 4)
            let f = CIFilter(name: "CIColorCubeWithColorSpace", parameters: [
                kCIInputImageKey: ColorTable.shoulder(image, amount: amount, white: 1),
                "inputCubeDimension": FilmLook.cubeSize, "inputCubeData": look.cubeData(amount: amount),
                "inputColorSpace": EditRenderer.displayP3,
            ])!
            let faded = linearPixel(f.outputImage!.cropped(to: image.extent), x: 4, y: 4)
            for k in 0..<3 { XCTAssertEqual(mixed[k], faded[k], accuracy: 2e-3, "\(look) \(amount)") }
        }
    }

    func testZeroAmountIsTheIdentityTable() {
        let n = FilmLook.cubeSize
        let table = FilmLook.chrome.cubeData(amount: 0).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        XCTAssertEqual(table.count, n * n * n * 4)
        // Red fastest, then green, then blue.
        for (r, g, b) in [(0, 0, 0), (n - 1, 0, 0), (0, n - 1, 0), (3, 7, 11), (n - 1, n - 1, n - 1)] {
            let i = ((b * n + g) * n + r) * 4
            XCTAssertEqual(table[i], Float(r) / Float(n - 1), accuracy: 1e-6)
            XCTAssertEqual(table[i + 1], Float(g) / Float(n - 1), accuracy: 1e-6)
            XCTAssertEqual(table[i + 2], Float(b) / Float(n - 1), accuracy: 1e-6)
            XCTAssertEqual(table[i + 3], 1)
        }
    }

    func testHalfAmountIsHalfway() {
        let n = FilmLook.cubeSize
        let full = FilmLook.slide.cubeData(amount: 1).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let half = FilmLook.slide.cubeData(amount: 0.5).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let i = ((20 * n + 5) * n + 28) * 4
        XCTAssertEqual(half[i], (full[i] + 28 / Float(n - 1)) / 2, accuracy: 1e-5)
    }

    /// No look inverts tones: a grey ramp stays in order, and black stays dark and white bright.
    func testGreyRampStaysInOrder() {
        for look in FilmLook.allCases {
            var previous = -1.0
            for i in 0...100 {
                let v = Double(i) / 100
                let out = look.map(SIMD3(repeating: v))
                let y = SRGB.luma(out.x, out.y, out.z)
                XCTAssertGreaterThanOrEqual(y, previous - 1e-9, "\(look) at \(v)")
                previous = y
            }
            XCTAssertLessThan(SRGB.luma(look.map(.zero).x, look.map(.zero).y, look.map(.zero).z), 0.06, "\(look)")
            XCTAssertGreaterThan(SRGB.luma(look.map(.one).x, look.map(.one).y, look.map(.one).z), 0.9, "\(look)")
        }
    }

    func testMonochromeLooksHaveNoColourAndOthersKeepIt() {
        let red = SIMD3<Double>(0.8, 0.2, 0.15)
        for look in [FilmLook.mono, .monoRed] {
            let out = look.map(red)
            XCTAssertEqual(out.x, out.y, accuracy: 1e-9)
            XCTAssertEqual(out.y, out.z, accuracy: 1e-9)
        }
        XCTAssertGreaterThan(FilmLook.monoRed.map(red).x, FilmLook.mono.map(red).x, "red filter brightens reds")
        let out = FilmLook.chrome.map(red)
        XCTAssertGreaterThan(out.x - out.z, 0.2)
        XCTAssertLessThan(out.x - out.z, red.x - red.z, "Chrome mutes colour")
        let vivid = FilmLook.slide.map(SIMD3(0.3, 0.6, 0.3))
        XCTAssertGreaterThan(vivid.y - vivid.x, 0.3, "Vivid Slide saturates")
        // Golden warms neutral grey; Pastel Neg is softer than Retro Slide.
        let grey = FilmLook.golden.map(SIMD3(repeating: 0.7))
        XCTAssertGreaterThan(grey.x - grey.z, 0.03, "Golden has a warm cast")
        let dark = SIMD3<Double>(repeating: 0.2), light = SIMD3<Double>(repeating: 0.8)
        func range(_ look: FilmLook) -> Double { look.map(light).y - look.map(dark).y }
        XCTAssertLessThan(range(.pastelNeg), range(.retroSlide))
    }

    func testHSVRoundTrips() {
        for c in [SIMD3<Double>(0.9, 0.1, 0.3), [0.2, 0.7, 0.4], [0.1, 0.2, 0.95], [0.5, 0.5, 0.5]] {
            let (h, s, v) = FilmLook.hsv(c)
            let back = FilmLook.rgb(h, s, v)
            for k in 0..<3 { XCTAssertEqual(back[k], c[k], accuracy: 1e-9) }
        }
    }

    func testS_CurveIsMonotonicAndPinned() {
        for c in [-1.0, -0.3, 0.45, 1] {
            XCTAssertEqual(FilmLook.sCurve(0, c), 0)
            XCTAssertEqual(FilmLook.sCurve(0.5, c), 0.5, accuracy: 1e-12)
            XCTAssertEqual(FilmLook.sCurve(1, c), 1)
            var previous = 0.0
            for i in 1...100 {
                let y = FilmLook.sCurve(Double(i) / 100, c)
                XCTAssertGreaterThanOrEqual(y, previous)
                previous = y
            }
        }
    }

    // MARK: Rendering

    private func patch(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CIImage {
        CIImage(color: CIColor(red: r, green: g, blue: b, alpha: 1, colorSpace: EditRenderer.linearSRGB)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))
    }

    private func mean(_ image: CIImage) -> SIMD3<Float> {
        var px = [Float](repeating: 0, count: 16 * 16 * 4)
        EditRenderer.context.render(image, toBitmap: &px, rowBytes: 16 * 16, bounds: CGRect(x: 0, y: 0, width: 16, height: 16),
                                    format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
        var s = SIMD3<Float>(repeating: 0)
        for i in 0..<256 { s += SIMD3(px[i * 4], px[i * 4 + 1], px[i * 4 + 2]) }
        return s / 256
    }

    func testFinishAppliesTheLookAndZeroIntensityDoesNothing() {
        let image = patch(0.1, 0.3, 0.05)
        let plain = mean(EditRenderer.finish(image, settings: EditSettings()))
        var s = EditSettings()
        s.look = .film(.mono)
        s.lookAmount = 0
        let off = mean(EditRenderer.finish(image, settings: s))
        for k in 0..<3 { XCTAssertEqual(off[k], plain[k], accuracy: 1e-4) }
        s.lookAmount = 1
        let mono = mean(EditRenderer.finish(image, settings: s))
        XCTAssertEqual(mono.x, mono.y, accuracy: 0.01, "black and white")
        XCTAssertEqual(mono.y, mono.z, accuracy: 0.01)
        s.lookAmount = 0.5
        let half = mean(EditRenderer.finish(image, settings: s))
        XCTAssertGreaterThan(half.y - half.x, 0.02, "half strength keeps some colour")
        XCTAssertLessThan(half.y - half.x, plain.y - plain.x)
    }
}

final class FilmShoulderTests: XCTestCase {
    func testShoulderEasesIntoWhite() {
        let knee = 0.88, end = 1.2
        XCTAssertEqual(ToneCurve.extendedReinhard(0.5, knee: knee, end: end), 0.5)
        XCTAssertEqual(ToneCurve.extendedReinhard(knee, knee: knee, end: end), knee, accuracy: 1e-12)
        XCTAssertEqual(ToneCurve.extendedReinhard(1.5, knee: knee, end: end), 1)
        XCTAssertEqual(ToneCurve.extendedReinhard(end - 1e-9, knee: knee, end: end), 1, accuracy: 1e-6)
        var previous = 0.0
        for i in 0...200 {
            let v = ToneCurve.extendedReinhard(Double(i) / 200 * 1.3, knee: knee, end: end)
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
