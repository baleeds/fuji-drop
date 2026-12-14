import CoreImage
@testable import LightsmithKit
import XCTest

/// `AutoBackground.pull`: none under the ramp, eased in over it, the owner's daylight pull from
/// `minGap`, the indoor one with Auto's indoor reading.
final class AutoBackgroundPullTests: XCTestCase {
    func testPullEasesInAndFollowsTheLight() throws {
        let t = AutoBackgroundTuning.self
        XCTAssertNil(AutoBackground.pull(gap: t.minGap - t.ramp, indoor: 0))
        let half = try XCTUnwrap(AutoBackground.pull(gap: t.minGap - t.ramp / 2, indoor: 0))
        XCTAssertEqual(half.share, 0.5, accuracy: 1e-9)
        XCTAssertEqual(half.exposure, t.outdoor.exposure / 2, accuracy: 1e-9)
        let full = try XCTUnwrap(AutoBackground.pull(gap: t.minGap + 1, indoor: 0))
        XCTAssertEqual([full.exposure, full.highlights, full.choke, full.share], [t.outdoor.exposure, t.outdoor.highlights, t.choke, 1])
        let room = try XCTUnwrap(AutoBackground.pull(gap: t.minGap, indoor: 1))
        XCTAssertEqual(room.exposure, t.indoor.exposure, accuracy: 1e-9)
        XCTAssertEqual(room.highlights, t.indoor.highlights, accuracy: 1e-9)
    }
}
