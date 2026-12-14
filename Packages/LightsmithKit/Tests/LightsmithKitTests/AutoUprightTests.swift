import XCTest
@testable import LightsmithKit

final class AutoUprightTests: XCTestCase {
    private func reading(level: Double? = nil, upright: Double? = nil, vertical: Double? = nil) -> UprightMeter.Reading {
        var r = UprightMeter.Reading()
        (r.level, r.upright, r.vertical) = (level, upright, vertical)
        return r
    }

    func testRollAndPartOfAModestTip() throws {
        let turn = try XCTUnwrap(AutoUpright.turn(reading(upright: 0.85, vertical: -6.5)))
        XCTAssertEqual(turn.straighten, 0.85, accuracy: 1e-9)
        XCTAssertEqual(turn.vertical, -6.5 * AutoUprightTuning.share, accuracy: 1e-9)
    }

    func testALargeTipIsRollOnly() throws {
        let turn = try XCTUnwrap(AutoUpright.turn(reading(upright: 1.8, vertical: -11.5)))
        XCTAssertEqual(turn.straighten, 1.8, accuracy: 1e-9)
        XCTAssertEqual(turn.vertical, 0)
    }

    func testLevelLinesAloneSetNoVertical() throws {
        let turn = try XCTUnwrap(AutoUpright.turn(reading(level: 1.25)))
        XCTAssertEqual(turn.straighten, 1.25, accuracy: 1e-9)
        XCTAssertEqual(turn.vertical, 0)
    }

    func testSmallOrNoReadingIsLeftAlone() {
        XCTAssertNil(AutoUpright.turn(reading(level: 0.1)))
        XCTAssertNil(AutoUpright.turn(reading(upright: 0.05, vertical: 0.2)))
        XCTAssertNil(AutoUpright.turn(reading()))
        // Level and upright lines that disagree.
        XCTAssertNil(AutoUpright.turn(reading(level: 1.5, upright: -0.5, vertical: -4)))
    }

    func testDetailsListTheTurn() {
        var after = EditSettings()
        (after.straighten, after.vertical) = (1.25, -4.6)
        let rows = AutoAdjust.changes(from: EditSettings(), to: after, asShot: (5500, 0))
        XCTAssertEqual(rows.map(\.id), ["Crop.Straighten", "Crop.Vertical"])
        XCTAssertEqual(rows.map(\.after), ["+1.2°", "-4.6°"])
    }
}
