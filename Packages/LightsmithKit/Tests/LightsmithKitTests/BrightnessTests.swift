import XCTest
@testable import LightsmithKit

final class BrightnessTests: XCTestCase {
    /// A flat image whose linear light is `linear` (0…1), encoded as sRGB.
    private func flat(linear: Float) -> GrayImage {
        let c = linear <= 0.0031308 ? linear * 12.92 : 1.055 * pow(linear, 1 / 2.4) - 0.055
        let v = UInt8((c * 255).rounded())
        return GrayImage(width: 16, height: 16, pixels: [UInt8](repeating: v, count: 256))
    }

    func testOneStopIsOne() {
        let stops = Brightness.stops(toMatch: flat(linear: 0.2), from: flat(linear: 0.1))
        XCTAssertEqual(stops, 1, accuracy: 0.05)
    }

    func testTwoStopsDarkerNeedsPlusTwo() {
        XCTAssertEqual(Brightness.stops(toMatch: flat(linear: 0.4), from: flat(linear: 0.1)), 2, accuracy: 0.05)
    }

    func testSameImageNeedsNothing() {
        XCTAssertEqual(Brightness.stops(toMatch: flat(linear: 0.3), from: flat(linear: 0.3)), 0, accuracy: 0.001)
    }

    func testBlackIsFlooredNotInfinite() {
        let black = GrayImage(width: 4, height: 4, pixels: [UInt8](repeating: 0, count: 16))
        XCTAssertTrue(Brightness.logAverage(black).isFinite)
    }

    /// The bright-half average reads only the brighter half: half black, half at 0.2 linear is
    /// 0.2; the darker half can change freely without moving it.
    func testBrightHalfIgnoresTheShadows() {
        let bright = flat(linear: 0.2).pixels[0]
        let a = GrayImage(width: 4, height: 4, pixels: [UInt8](repeating: 0, count: 8) + [UInt8](repeating: bright, count: 8))
        let b = GrayImage(width: 4, height: 4, pixels: [UInt8](repeating: 30, count: 8) + [UInt8](repeating: bright, count: 8))
        XCTAssertEqual(Brightness.brightHalfLogAverage(a), log2(0.2), accuracy: 0.02)
        XCTAssertEqual(Brightness.brightHalfLogAverage(a), Brightness.brightHalfLogAverage(b), accuracy: 1e-6)
        XCTAssertEqual(Brightness.brightHalfLogAverage(flat(linear: 0.4)) - Brightness.brightHalfLogAverage(flat(linear: 0.1)), 2, accuracy: 0.05)
    }
}
