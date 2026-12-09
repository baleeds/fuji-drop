@testable import FujiDropKit
import simd
import XCTest

/// Reading the camera's turn from the picture's lines (`UprightMeter`).
final class UprightMeterTests: XCTestCase {
    let (w, h) = (900, 600)

    /// A light picture with dark lines `lines` (pixels, y down), 3 px wide, softly edged.
    func picture(_ lines: [(SIMD2<Double>, SIMD2<Double>)], noise: Float = 0) -> [Float] {
        var luma = [Float](repeating: 200, count: w * h)
        var rng = SystemRandomNumberGenerator()
        for y in 0..<h { for x in 0..<w {
            let p = SIMD2(Double(x) + 0.5, Double(y) + 0.5)
            var d = Double.infinity
            for (a, b) in lines {
                let t = max(0, min(1, simd_dot(p - a, b - a) / simd_length_squared(b - a)))
                d = min(d, simd_distance(p, a + t * (b - a)))
            }
            let ink = Float(max(0, min(1, 2 - d)))
            luma[y * w + x] = 200 - 150 * ink + (noise > 0 ? Float.random(in: -noise...noise, using: &rng) : 0)
        } }
        return luma
    }

    /// The sea: darker below a horizon that runs down 2° to the right. Straighten +2 levels it.
    func testHorizon() {
        let slope = tan(2 * Double.pi / 180)
        var luma = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w {
            let edge = 280 + slope * Double(x)
            // Each pixel's share of sky, as a lens draws the edge.
            let sky = max(0, min(1, edge - Double(y)))
            luma[y * w + x] = Float(90 + 120 * sky)
        } }
        let r = UprightMeter.measure(luma: luma, width: w, height: h)
        XCTAssertEqual(try XCTUnwrap(r.level), 2, accuracy: 0.05)
        XCTAssertNil(r.upright)
        XCTAssertEqual(try XCTUnwrap(r.straighten), 2, accuracy: 0.05)
    }

    /// Posts seen by a camera tipped up 8° and rolled 1.5°: they lean together towards a point
    /// above. The meter finds the roll and the tip.
    func testUprightsFromATippedCamera() {
        let focal35 = 35.0
        let f = Upright.focalPixels(focal35, extent: CGRect(x: 0, y: 0, width: w, height: h))
        let c = SIMD2(Double(w) / 2, Double(h) / 2)
        // Camera turns, y down: tipped up is a turn about x; rolled clockwise (so Straighten +1.5
        // fixes it) is a turn about z.
        let camera = Upright.rotation(-1.5, axis: [0, 0, 1]) * Upright.rotation(8, axis: [1, 0, 0])
        func project(_ p: SIMD3<Double>) -> SIMD2<Double> {
            let q = camera.transpose * p
            return c + f * SIMD2(q.x, q.y) / q.z
        }
        let posts = [-3.0, -1.6, -0.4, 0.9, 2.2, 3.4].map { x in (project([x, -1.5, 8]), project([x, 1.5, 8])) }
        let r = UprightMeter.measure(luma: picture(posts), width: w, height: h, focal35: focal35)
        XCTAssertEqual(try XCTUnwrap(r.upright), 1.5, accuracy: 0.15)
        XCTAssertEqual(try XCTUnwrap(r.vertical), 8, accuracy: 0.5)
    }

    /// Nothing straight: no reading.
    func testNoLinesNoReading() {
        var luma = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w {
            luma[y * w + x] = 128 + 60 * Float(sin(Double(x) / 37 + sin(Double(y) / 23) * 3) * cos(Double(y) / 41))
        } }
        let r = UprightMeter.measure(luma: luma, width: w, height: h)
        XCTAssertNil(r.straighten)
    }
}
