import CoreImage
@testable import LightsmithKit
import XCTest

/// The sharpening map (`SharpeningMap`): mid grey, brighter and darker where sharpening acts, made only
/// when a render asks for it and never held in the picture's place.
final class SharpeningMapTests: XCTestCase {
    func testWithoutSharpeningTurnsEverySharpeningOff() {
        var s = EditSettings()
        s.sharpening = 0.4
        s[.subject].sharpening = 0.3
        s[.subject].texture = 0.2
        s.noise = EditSettings.Noise(luminance: 0.2, color: 0.5, sharpness: 0.6)
        let finished = SharpeningMap.finishedWithoutSharpening(s)
        XCTAssertEqual(finished.sharpening, 0)
        XCTAssertEqual(finished[.subject].sharpening, 0)
        XCTAssertEqual(finished[.subject].texture, 0.2, "Texture isn't sharpening")
        XCTAssertEqual(finished.noise, s.noise, "the edit's decode, so its analysis fits")
        let source = try! ZoomedRenderTests.fixture(width: 600, height: 400)
        XCTAssertEqual(SharpeningMap.decodedWithoutSharpening(s, source: source).noise?.sharpness, 0)
        XCTAssertEqual(SharpeningMap.decodedWithoutSharpening(s, source: source).noise?.luminance, 0.2)
    }

    func testTheMapIsGreyAndShowsWhereSharpeningActs() throws {
        let source = try ZoomedRenderTests.fixture(width: 1200, height: 800)
        var s = EditSettings.unedited(source)
        s.sharpening = 1
        let engine = PhotoEngine(source: source, baseExposure: s.baseExposure, previewLongEdge: 1200)
        let picture = try XCTUnwrap(engine.render(.init(settings: s, scopes: false))?.image)
        let map = try XCTUnwrap(engine.render(.init(settings: s, scopes: false, sharpeningMap: true))?.image)
        let px = EditRenderer.rgbaFloats(CIImage(cgImage: map), bounds: CGRect(x: 0, y: 0, width: map.width, height: map.height),
                                         colorSpace: nil)
        var colour: Float = 0
        for i in stride(from: 0, to: px.count, by: 4) { colour = max(colour, abs(px[i] - px[i + 1]), abs(px[i + 1] - px[i + 2])) }
        XCTAssertLessThan(colour, 0.01, "grey")
        // With no sharpening at all, the map is mid grey all over; with it, edges show.
        var none = s
        none.sharpening = 0
        none.noise?.sharpness = 0
        let flat = try XCTUnwrap(engine.render(.init(settings: none, scopes: false, sharpeningMap: true))?.image)
        let a = EditRenderer.rgbaFloats(CIImage(cgImage: map), bounds: CGRect(x: 0, y: 0, width: map.width, height: map.height), colorSpace: nil)
        let b = EditRenderer.rgbaFloats(CIImage(cgImage: flat), bounds: CGRect(x: 0, y: 0, width: flat.width, height: flat.height), colorSpace: nil)
        XCTAssertGreaterThan(zip(a, b).map { abs($0 - $1) }.max() ?? 0, 0.05, "sharpening shows, boosted")
        let grey = b.enumerated().filter { $0.offset % 4 != 3 }.map(\.element)
        XCTAssertLessThan((grey.max() ?? 1) - (grey.min() ?? 0), 0.01, "nothing sharpened: flat grey")
        // The picture is still the picture.
        let again = try XCTUnwrap(engine.render(.init(settings: s, scopes: false))?.image)
        let c = EditRenderer.rgbaFloats(CIImage(cgImage: again), bounds: CGRect(x: 0, y: 0, width: again.width, height: again.height), colorSpace: nil)
        let d = EditRenderer.rgbaFloats(CIImage(cgImage: picture), bounds: CGRect(x: 0, y: 0, width: picture.width, height: picture.height), colorSpace: nil)
        XCTAssertEqual(zip(c, d).map { abs($0 - $1) }.max() ?? 1, 0, "the map never stands in for the picture")
    }
}
