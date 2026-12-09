import CoreImage
@testable import FujiDropKit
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
}
