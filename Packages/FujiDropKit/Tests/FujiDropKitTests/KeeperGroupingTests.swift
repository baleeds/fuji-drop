import XCTest
@testable import FujiDropKit

final class KeeperGroupingTests: XCTestCase {
    private struct K {
        let id: String
        let t: TimeInterval?
        let moment: String?
    }

    private func group(_ items: [K]) -> [[String]] {
        KeeperGrouping.moments(items, date: { $0.t.map(Date.init(timeIntervalSinceReferenceDate:)) },
                               moment: \.moment).map { $0.map(\.id) }
    }

    func testRememberedMomentsStayTogetherAcrossTime() {
        let items = [K(id: "a", t: 0, moment: "m1"), K(id: "b", t: 100, moment: "m2"),
                     K(id: "c", t: 600, moment: "m1")]
        XCTAssertEqual(group(items), [["a", "c"], ["b"]])
    }

    func testLoosePhotosGroupByBurstOnly() {
        let items = [K(id: "a", t: 0, moment: nil), K(id: "b", t: 2, moment: nil),
                     K(id: "c", t: 10, moment: nil), K(id: "d", t: 12, moment: nil)]
        XCTAssertEqual(group(items), [["a", "b"], ["c", "d"]])
    }

    func testLoosePhotoDoesNotJoinARememberedMoment() {
        let items = [K(id: "a", t: 0, moment: "m"), K(id: "b", t: 1, moment: nil),
                     K(id: "c", t: 2, moment: "m")]
        XCTAssertEqual(group(items), [["a", "c"], ["b"]])
    }

    func testSortsByDateWithUndatedFirst() {
        let items = [K(id: "late", t: 50, moment: nil), K(id: "undated", t: nil, moment: nil),
                     K(id: "early", t: 0, moment: nil)]
        XCTAssertEqual(group(items), [["undated"], ["early"], ["late"]])
    }
}
