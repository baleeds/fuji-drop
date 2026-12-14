import CoreImage
@testable import LightsmithKit
import XCTest

/// `AutoSky`'s land reading (the meter without the sky's cells) on a made-up grid (no samples needed).
final class AutoSkyTests: XCTestCase {
    /// A 96×64 frame: the top half bright "sky", the bottom half dark "land".
    private func grid() -> AutoAdjust.Meter.Grid {
        let sky = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: CGRect(x: 0, y: 32, width: 96, height: 32))
        let land = CIImage(color: CIColor(red: 0.05, green: 0.05, blue: 0.05)).cropped(to: CGRect(x: 0, y: 0, width: 96, height: 32))
        return AutoAdjust.Meter.Grid(sky.composited(over: land))
    }

    /// Per cell, 1 in the top half (row 0 at the top), 0 below.
    private func topHalf(_ g: AutoAdjust.Meter.Grid) -> [Double] {
        (0..<(g.width * g.height)).map { $0 / g.width < g.height / 2 ? 1 : 0 }
    }

    /// A subject (a bird) all in the sky: with the sky kept out, it's not a subject, and the
    /// land's centre is metered: a finite reading of the land, not 0/0.
    func testSubjectInTheSkyFallsBackToTheLandsCentre() {
        let g = grid(), sky = topHalf(g)
        let land = AutoAdjust.Meter.read(g, subject: sky, keep: sky.map { 1 - $0 }, compensation: 0)
        XCTAssertFalse(land.subject)
        XCTAssertTrue(land.mean.isFinite)
        XCTAssertTrue(land.brightEnd.isFinite)
        // The land's reading, stops under the sky's (the subject's, metered without `keep`).
        let whole = AutoAdjust.Meter.read(g, subject: sky, compensation: 0)
        XCTAssertTrue(whole.subject)
        XCTAssertLessThan(land.mean, whole.mean - 3)
    }

    /// Without `keep` the reading is as before: the subject's own cells.
    func testWithoutKeepTheSubjectIsMetered() {
        let g = grid(), sky = topHalf(g)
        let subject = AutoAdjust.Meter.read(g, subject: sky, compensation: 0)
        let land = AutoAdjust.Meter.read(g, subject: sky.map { 1 - $0 }, compensation: 0)
        XCTAssertTrue(subject.subject && land.subject)
        XCTAssertGreaterThan(subject.mean, land.mean + 3)
    }

    /// The horizon's bands: a 10×10 mask, sky in rows 0–3, a soft edge in row 4, land below;
    /// with radius 2 the sky's band is row 3 (2 from the land's first row, 5) and the land's is
    /// row 5 (2 from the sky's last row, 3); the soft row is in neither.
    func testHorizonBands() {
        let w = 10, h = 10
        let mask: [Float] = (0..<(w * h)).map { i in i / w < 4 ? 1 : i / w == 4 ? 0.3 : 0 }
        let band = AutoSky.horizon(mask, width: w, height: h, radius: 2)
        XCTAssertEqual(Set(band.sky.map { $0 / w }), [3])
        XCTAssertEqual(Set(band.land.map { $0 / w }), [5])
        XCTAssertEqual(band.sky.count, w)
    }
}
